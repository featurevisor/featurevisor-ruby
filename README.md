# Featurevisor Ruby SDK <!-- omit in toc -->

The Featurevisor Ruby SDK evaluates flags, variations and variables in Ruby applications, from a datafile it holds in memory.

## Table of contents <!-- omit in toc -->

- [Install](#install)
- [Create an instance](#create-an-instance)
  - [Concurrency](#concurrency)
- [Context](#context)
- [Check a flag](#check-a-flag)
- [Get a variation](#get-a-variation)
- [Get a variable](#get-a-variable)
  - [Typed methods](#typed-methods)
  - [Composed variables](#composed-variables)
- [Default values](#default-values)
- [Evaluate everything at once](#evaluate-everything-at-once)
  - [Hand results from server to client](#hand-results-from-server-to-client)
- [Sticky values](#sticky-values)
- [Update the datafile](#update-the-datafile)
  - [Merge or replace](#merge-or-replace)
  - [Refresh on an interval](#refresh-on-an-interval)
- [Child instances](#child-instances)
- [Events](#events)
  - [`datafile_set`](#datafile_set)
  - [`context_set`](#context_set)
  - [`sticky_features_set`](#sticky_features_set)
  - [`sticky_variables_set`](#sticky_variables_set)
  - [`error`](#error)
- [Diagnostics](#diagnostics)
  - [Evaluation errors](#evaluation-errors)
- [Evaluation details](#evaluation-details)
  - [Evaluation reasons](#evaluation-reasons)
- [Modules](#modules)
  - [Dependency evaluations](#dependency-evaluations)
  - [Register a module](#register-a-module)
  - [Read the datafile from a module](#read-the-datafile-from-a-module)
- [Schemas](#schemas)
  - [Create a schemas instance](#create-a-schemas-instance)
  - [Validate a value](#validate-a-value)
  - [Read the issues](#read-the-issues)
  - [Get a handle](#get-a-handle)
  - [Read constraints and choices](#read-constraints-and-choices)
  - [Read annotations](#read-annotations)
  - [Start a form](#start-a-form)
  - [Follow the values typed so far](#follow-the-values-typed-so-far)
  - [Leave out what does not apply](#leave-out-what-does-not-apply)
  - [Show what is left](#show-what-is-left)
  - [Validate again at the right time](#validate-again-at-the-right-time)
  - [Choose the messages](#choose-the-messages)
  - [Check in code](#check-in-code)
  - [Options from your application](#options-from-your-application)
  - [Read form data](#read-form-data)
  - [Validate on the server](#validate-on-the-server)
  - [Listen for changes](#listen-for-changes)
  - [Patterns](#patterns)
  - [Failing closed](#failing-closed)
  - [Fields validated alone](#fields-validated-alone)
- [Close](#close)
- [OpenFeature](#openfeature)
- [CLI usage](#cli-usage)
  - [Test](#test)
  - [Test against local monorepo's example-1](#test-against-local-monorepos-example-1)
  - [Benchmark](#benchmark)
  - [Assess distribution](#assess-distribution)
- [GitHub repositories](#github-repositories)
- [Development](#development)
  - [Setting up](#setting-up)
  - [Running tests](#running-tests)
  - [Releasing](#releasing)
  - [Release notes](#release-notes)
- [License](#license)

<!-- FEATUREVISOR_DOCS_BEGIN -->

## Install

Add the gem to your application's Gemfile:

```ruby
gem 'featurevisor', '~> 4.0'
```

Then run `bundle install`, or install it yourself with `gem install featurevisor -v "~> 4.0"`. Upgrading an existing application? Follow the [Ruby migration guide](https://featurevisor.com/docs/migrations/v4/ruby/).

## Create an instance

Fetch a [datafile](https://featurevisor.com/docs/building-datafiles/) and create an instance with it:

```ruby
require 'featurevisor'
require 'net/http'
require 'json'

datafile_url = 'https://cdn.example.com/featurevisor-all.json'
response = Net::HTTP.get_response(URI(datafile_url))
unless response.is_a?(Net::HTTPSuccess)
  raise "Datafile request failed: HTTP #{response.code}"
end

datafile_content = JSON.parse(response.body, symbolize_names: true)

f = Featurevisor.create_featurevisor(
  datafile: datafile_content
)
begin
  puts f.is_enabled('checkout', { userId: 'user-4' })
ensure
  f.close
end
```

This example closes the instance at once. In a long running application, keep it for every evaluation and close it at shutdown. Parse a datafile with `symbolize_names: true`, which the SDK needs, or pass the JSON string and let the SDK parse it. Every option is optional, so an instance can start without a datafile and [receive one later](#update-the-datafile):

| Option                                | Sets                             |
| ------------------------------------- | -------------------------------- |
| `datafile`                            | The datafile to evaluate         |
| `context`                             | The [instance context](#context) |
| `sticky_features`, `sticky_variables` | [Sticky values](#sticky-values)  |
| `log_level`, `on_diagnostic`          | [Diagnostics](#diagnostics)      |
| `modules`                             | [Modules](#modules)              |

Create one instance and reuse it. On a server that handles many users, give each request a [child instance](#child-instances).

### Concurrency

On MRI, evaluations are safe from many threads, since warm reads rely on MRI's execution model. Other Ruby implementations are not guaranteed. `set_datafile`, `set_context`, `set_sticky_features`, `set_sticky_variables`, `add_module` and `remove_module` can run on any thread while others evaluate: each publishes a complete new value, and merges from several threads at once lose no update. An evaluation already running may finish with what it started with. Call `close` once nothing uses the instance. Module, event and diagnostic callbacks synchronize any state of their own.

## Context

Context is a plain hash of [attribute](https://featurevisor.com/docs/attributes/) values, with symbol keys. The instance keeps a context of its own, and each evaluation can add to it.

Set it when creating the instance:

```ruby
f = Featurevisor.create_featurevisor(
  datafile: datafile_content,
  context: {
    country: 'nl'
  }
)
```

Add to it later with `set_context`, or replace it by passing `true` as the second argument:

```ruby
f.set_context({
  userId: 'user-4'
})

f.set_context({
  userId: 'user-2',
  country: 'nl'
}, true)
```

Context passed to an evaluation is merged over the instance context for that call only:

```ruby
context = {
  userId: 'user-4',
  country: 'nl'
}

f.is_enabled('checkout', context)
```

`get_context` returns the instance context, and `get_context({ country: 'de' })` shows it merged with extra values without storing them.

Dates compare as portable timestamp strings, `Time` or `DateTime`, by their instant, truncated to milliseconds. Offsets stay within 14 hours and years within 1 and 9999. A plain `Date` has no time or offset, so pass `Time.utc(2026, 1, 1)` or `'2026-01-01T00:00:00Z'` instead. `before` and `after` also read a date alone as text, such as `'2026-12-24'`, on either side, as midnight UTC of that day. A day that does not exist, such as `'2026-02-30'`, never matches.

## Check a flag

`is_enabled` reads a [flag](https://featurevisor.com/docs/flags/). Dutch users have the new `checkout`:

```ruby
context = {
  userId: 'user-4',
  country: 'nl'
}

if f.is_enabled('checkout', context)
  # show the new checkout
end
```

## Get a variation

`get_variation` returns the [variation](https://featurevisor.com/docs/variations/) of a feature, or `nil` if the feature is disabled or has none:

```ruby
variation = f.get_variation('pricing', context)

if variation == 'treatment'
  # show the new pricing
end
```

For `user-4` it returns `'control'`, and for `user-2` it returns `'treatment'`.

## Get a variable

`get_variable` reads a [feature variable](https://featurevisor.com/docs/variables/#feature-variables) with a feature key and a variable key. For `user-4`, the `netherlands` rule sets the buy button's label to `'Nu kopen'`:

```ruby
label = f.get_variable('buyButton', 'label', context)
```

With a context as its second argument, it reads a [global variable](https://featurevisor.com/docs/variables/#global-variables) instead. `supportEmail` returns `'support-nl@example.com'` for `user-4`:

```ruby
email = f.get_variable('supportEmail', context)
```

A string second argument means a feature variable, and a hash means context for a global variable. The typed methods below follow the same rule.

Treat returned hashes and arrays as read only. The SDK can share them with its datafile rather than copy them on every evaluation, so copy a value before changing it, and never change a datafile after passing it to the instance.

### Typed methods

Each typed method returns `nil` when the value has a different type, and never converts it. `get_variable_integer` returns `nil` for the string `'1'`, and `get_variable_boolean` returns `nil` for `'true'`.

`get_variable_number` reads a variable of [type `number`](https://featurevisor.com/docs/variables/#number) as a `Float`, and also `double` in datafiles built before v4.

| Method                 | Returns                      |
| ---------------------- | ---------------------------- |
| `get_variable_boolean` | `true` or `false`            |
| `get_variable_string`  | `String`                     |
| `get_variable_integer` | `Integer`                    |
| `get_variable_number`  | `Float`, whole or fractional |
| `get_variable_array`   | `Array`                      |
| `get_variable_object`  | `Hash`                       |
| `get_variable_json`    | Any JSON value               |

```ruby
settings = f.get_variable_object('checkoutSettings', context)
# { currency: 'EUR', paymentMethods: ['card'] }
```

### Composed variables

Read a [composed global variable](https://featurevisor.com/docs/variables/#compose-values) like any other global variable. For a string `compose` alias, choose the getter for the source's type, such as `get_variable_string` for an alias of `supportEmail`. It returns what the source's own getter returns, including decoded JSON and `nil`, with no wrapper or copy.

A composition is evaluated in this order:

1. A sticky value for the whole variable, which skips everything after it.
2. Root `conditions`. When they miss, no source is read and no override runs. The result is `disabledValue` when supplied, otherwise `nil`, with reason `conditions_unmet`.
3. The sources, with their own sticky values, the context and modules taking part as usual.
4. The [overrides](https://featurevisor.com/docs/variables/#override-composed-values), which run as they do for any global variable.

Compositions have no `defaultValue` or `useDefaultWhenDisabled`. With no override match, the reason is `variable_composed`, and a match reports `variable_override_rule`, with `variable_override_paths` listing every override that changed the value. Only the outer hash of a composition is fresh, so treat what it holds as read only.

## Default values

Pass `default_variation_value` or `default_variable_value` in the options for when an evaluation produces no value, such as a feature missing from the datafile:

```ruby
label = f.get_variable(
  'buyButton',
  'label',
  context,
  { default_variable_value: 'Buy' }
)
```

A default counts as given whenever the key is present, so `''`, `0`, `false` and `nil` are all valid defaults.

A failed variation or variable returns the call's default whatever failed: a module's `before_evaluation` or `after_evaluation`, the evaluation or its dependencies, a global variable's included. The detailed evaluation carries it too, with reason `error`, so `evaluate_variation`, `evaluate_variable`, the getters and observers agree. Without a default, a failed read returns `nil`. A failed flag is `false`.

## Evaluate everything at once

`get_feature_evaluations` evaluates every loaded feature, or only the keys you pass:

```ruby
f.get_feature_evaluations(context, %w[checkout pricing buyButton])
# {
#   checkout: { enabled: true },
#   pricing: { enabled: true, variation: 'control' },
#   buyButton: {
#     enabled: true,
#     variation: 'treatment',
#     variables: { label: 'Nu kopen', colour: '#2563eb' }
#   }
# }
```

`get_variable_evaluations` does the same for global variables:

```ruby
f.get_variable_evaluations(context, %w[supportEmail checkoutSettings])
```

To see what is loaded without evaluating anything:

- `get_feature_keys` lists every feature in the datafile, enabled or not.
- `get_variable_keys` lists global variables, and `get_variable_keys('buyButton')` lists that feature's variables.
- `has_variations?('pricing')` is `true` when a feature has variations, and `false` for an unknown feature.

### Hand results from server to client

Both results have the shape [sticky values](#sticky-values) take. A server can evaluate once per request and pass the results to the browser, so the first render matches what the server saw. The JavaScript SDK's [sticky values](https://featurevisor.com/docs/sdks/javascript/#hand-results-from-server-to-client) read them there.

## Sticky values

Sticky values take precedence over the datafile. Use them to keep a user's result fixed, to answer before a datafile has loaded, or in unit tests:

```ruby
f = Featurevisor.create_featurevisor(
  sticky_features: {
    checkout: { enabled: true },
    pricing: {
      enabled: true,
      variation: 'treatment'
    }
  },
  sticky_variables: {
    supportEmail: 'support@example.com'
  }
)
```

A sticky feature can also set `variables`. Change sticky values later with `set_sticky_features` and `set_sticky_variables`. Both merge by default, and replace the whole map when the second argument is `true`:

```ruby
f.set_sticky_features({
  checkout: { enabled: false }
}, true)
```

Treat sticky maps as read only once given to an instance, and change them only through these methods.

## Update the datafile

`set_datafile` gives the instance a newer datafile, parsed with symbol keys or as a JSON string:

```ruby
f.set_datafile(datafile_content)
```

It returns `true` when the datafile is accepted, even if nothing changed, and `false` when it is rejected or the instance is closed. A rejected datafile leaves the previous one in place and is reported through [diagnostics](#diagnostics).

### Merge or replace

By default, the new datafile is merged into the current one:

- Its features, segments and global variables replace those with the same keys.
- Definitions it does not contain are kept.
- Its `revision` and `schemaVersion` are taken.

Pass `true` to replace the current datafile entirely. Do this when refreshing a complete datafile, so definitions removed from it do not linger:

```ruby
f.set_datafile(datafile_content, true)
```

Merging is what lets one instance hold datafiles for several [targets](https://featurevisor.com/docs/targets/), loaded as each part of the application needs them. See [Loading datafiles on demand](https://featurevisor.com/docs/use-cases/on-demand-datafiles/).

### Refresh on an interval

Fetch the datafile again every few minutes, from one thread:

```ruby
refresh = Thread.new do
  loop do
    sleep(5 * 60)
    begin
      response = Net::HTTP.get_response(URI(datafile_url))
      next unless response.is_a?(Net::HTTPSuccess)

      f.set_datafile(JSON.parse(response.body, symbolize_names: true), true)
    rescue StandardError => error
      warn "Could not refresh datafile: #{error.message}"
    end
  end
end
```

A failed fetch keeps the previous datafile. `set_datafile` does not raise for an invalid datafile, it reports it through diagnostics. Stop the thread with `refresh.kill` when you stop, since `close` does not stop your threads. Each accepted update emits [`datafile_set`](#datafile-set).

## Child instances

A server handles many users at once, so give each request a child with its own context:

```ruby
child = f.spawn({
  userId: 'user-4',
  country: 'nl'
})

child.is_enabled('checkout')
```

- The child copies the parent's context keys when it is spawned, and its own values win. Keys the parent adds later still reach it.
- Sticky values are not inherited. Pass `{ sticky_features: ... }` as the second argument when the child needs some.
- A child has the parent's evaluation methods, plus `get_context`, `set_context`, `set_sticky_features`, `set_sticky_variables`, `on` and `close`.
- `close` removes the child's listeners, including the ones it registered on its parent.

## Events

`on` subscribes to an event with a block and returns a lambda that unsubscribes.

### `datafile_set`

Emitted for every accepted datafile:

```ruby
unsubscribe = f.on('datafile_set') do |event|
  revision = event[:revision]
  previous_revision = event[:previousRevision]
  revision_changed = event[:revisionChanged]
  replaced = event[:replaced]
  features = event[:features]
  variables = event[:variables]
  segments = event[:segments]

  # evaluate the listed features and variables again
end

unsubscribe.call
```

`replaced` says whether the datafile replaced the previous one or merged into it. `features` and `variables` list the keys whose results may have changed: those added, updated or removed, and those that depend on them through conditions, segments and composition sources, however indirectly. Evaluate those again and you have everything that changed.

`segments` lists the segments whose definitions were added, changed or, on a replace, removed. If a new datafile has the `netherlands` segment take Belgium too, `segments` is `[:netherlands]`, and `features` and `variables` include `checkout` and `supportEmail`, whose conditions read it. The first datafile lists every feature, global variable and segment. `sections` lists the changed entries of each [datafile section](#read-the-datafile-from-a-module), such as `schemas`.

### `context_set`

Emitted by `set_context`:

```ruby
f.on('context_set') do |event|
  context = event[:context] # the new instance context
  keys = event[:keys] # the top level keys whose values changed
end
```

`keys` compares values, so a key set again to the value it already holds is not listed. Starting from the instance context `{ userId: 'user-4', country: 'nl' }`:

```ruby
f.set_context(
  country: 'de'
)
# keys: [:country]

f.set_context(
  country: 'de',
  plan: 'paid'
)
# keys: [:plan]

f.set_context(
  {
    userId: 'user-4',
    country: 'de'
  },
  true
)
# keys: [:plan]
```

A replace also lists the keys it removed, as `plan` above. Hashes and arrays compare item by item, and numbers by value, so `30` and `30.0` are the same, but a hash or array given again as the same object counts as changed, since it may have been changed in place.

### `sticky_features_set`

Emitted by `set_sticky_features`, with `features`, every feature that had a sticky value before the call or has one after it, and `replaced`:

```ruby
f.on('sticky_features_set') { |event| puts event[:features] }
```

### `sticky_variables_set`

Emitted by `set_sticky_variables`, with `variables` and `replaced`:

```ruby
f.on('sticky_variables_set') { |event| puts event[:variables] }
```

### `error`

Emitted for every diagnostic at `error`:

```ruby
f.on('error') { |event| warn event[:diagnostic][:message] }
```

## Diagnostics

The SDK reports what happens during evaluation as diagnostics, at one of five levels: `fatal`, `error`, `warn`, `info` and `debug`. By default, those at `info` and above go to the console with a `[Featurevisor]` prefix.

`debug` shows how each value was evaluated, which helps when a result surprises you. Set the level when creating the instance, or later:

```ruby
f = Featurevisor.create_featurevisor(log_level: 'debug')

f.set_log_level('warn')
```

The Ruby SDK does not report `condition_read_missing`, the optional `debug` diagnostic for a comparison that [reads its other side](https://featurevisor.com/docs/conditions/#compare-with-another-value) and finds nothing on one side.

To send diagnostics somewhere other than the console, pass a handler:

```ruby
f = Featurevisor.create_featurevisor(
  on_diagnostic: ->(diagnostic) {
    # send diagnostic[:level], [:code], [:message] and [:details] to your observability system
  }
)
```

Every diagnostic has `:level`, `:code`, `:message` and a `:details` hash. Values about an evaluation, such as `featureKey`, `variableKey`, `reason` and `evaluation`, are in `:details`. `:module`, `:moduleName` and `:originalError` say where an error came from, when known. A handler that raises stops neither other handlers nor evaluations.

### Evaluation errors

`conditions_parse_error` is an `error` diagnostic for malformed stringified conditions. It fires once per selector per datafile load, on first read for v4 datafiles and during `set_datafile` for v3 datafiles. Its `:details` contain `conditions` with the raw string, `entityType` and `entityKey`.

Replacing an entity, either in a full replacement or a partial merge, allows its diagnostic to fire again. Retained entities do not repeat it.

The whole malformed selector evaluates to `false`, even under `not`, while other entities keep working and `set_datafile` returns `true` for an otherwise valid datafile. A malformed root gate is unmet and reports `conditions_unmet`.

`condition_unsupported` is a `warn` diagnostic for conditions written for a newer release than the SDK, such as an operator or a `valueFrom` source it does not know. Its `:details` contain `entityType`, `entityKey`, `construct`, naming what the SDK did not know, and the datafile's `featurevisorVersion`. It fires once per definition and datafile. A package's conditions, such as a schema's, report it too, once for each entry, set of readers and construct. The SDK remembers 1,000 of those reports per datafile and then starts over, so a construct may report again, though never on every call. The whole conditions block that holds the construct evaluates to `false`, even under `not`, as a parse failure does. Upgrade the SDK, or keep the construct out of the datafile with [`engines`](https://featurevisor.com/docs/targets/#applications-on-older-sdks) on its target.

Dependency cycles, and chains of more than 256 dependencies, fail the whole evaluation with reason `error`. SDK evaluation errors return the ordinary false or `nil` result, and other entities keep working.

## Evaluation details

The `evaluate` methods return how a value was reached, not only the value:

```ruby
f.evaluate_flag('checkout', context)
f.evaluate_variation('pricing', context)
f.evaluate_variable('buyButton', 'label', context)
f.evaluate_variable('supportEmail', context)
```

For `user-4`, `evaluate_flag` returns:

```ruby
{
  type: 'flag',
  key: 'checkout',
  feature_key: 'checkout',
  reason: 'rule',
  bucket_key: 'user-4.checkout',
  bucket_value: 89312,
  rule_key: 'netherlands',
  enabled: true
}
```

Every evaluation has a `:type`, a `:key` and a `:reason`. `:key` names what was read: the feature's key for flags, variations and a feature's variables, the feature a [module](#modules) redirected to when it changed `:feature_key`, and a global variable's own key. Others appear when they apply:

- `:feature_key`, absent for global variables, so check for it before using it
- `:bucket_key` and `:bucket_value`, from 0 to 100,000, and the `:rule_key` that matched
- `:enabled`, `:variation` and `:variation_value`
- `:variable_key`, `:variable_value`, `:variable_schema` and `:variable`, the global variable's definition
- `:variable_override_key` and `:variable_override_index` when a keyed override matched, and `:variable_override_path` for a nested one
- `:variable_override_paths`, every override path matched in order, for [accumulating overrides](https://featurevisor.com/docs/mutations/#accumulate-overrides). The singular fields describe the last match
- `:conditions` when a [root gate](https://featurevisor.com/docs/conditions/) stopped the evaluation
- `:error` when evaluation failed
- `:details`, a package's own answer, in an evaluation whose `:type` is the package's, such as a [schema](#schemas) validation's

Reasons are strings, as `Featurevisor::EvaluationReason` holds them, so compare them with `==`. A package's reason, such as a schema's `valid`, is a string too.

### Evaluation reasons

[Test specs](https://featurevisor.com/docs/testing/) can assert them.

| Reason                        | Meaning                                                                          |
| ----------------------------- | -------------------------------------------------------------------------------- |
| `feature_not_found`           | The feature is not in the datafile                                               |
| `disabled`                    | The feature is disabled                                                          |
| `no_variations`               | A variation was requested from a feature without variations                      |
| `variation_disabled`          | A disabled feature returned its `disabledVariationValue`                         |
| `variable_not_found`          | The feature variable or global variable is not in the datafile                   |
| `variable_default`            | The variable returned its default value                                          |
| `variable_composed`           | A global variable read its composition sources with no override match            |
| `variable_disabled`           | A disabled feature returned the variable's disabled value                        |
| `variable_override_variation` | A feature variable override matched inside a variation                           |
| `variable_override_rule`      | A feature variable override or global variable override matched                  |
| `conditions_unmet`            | Root conditions did not match. See `:conditions`                                 |
| `no_match`                    | No rule, allocation or variation matched, or the bucket fell outside the rollout |
| `forced`                      | A `force` entry supplied the result                                              |
| `sticky`                      | A sticky value supplied the result                                               |
| `rule`                        | A matching rule supplied the result                                              |
| `allocated`                   | Bucketing allocated the result                                                   |
| `error`                       | Evaluation failed. See `:error`                                                  |

## Modules

A module hooks into evaluation. It can change the context before an evaluation, change the result after it, see every result the caller gets, or decide how users are bucketed. Every part is optional:

```ruby
audit_module = {
  name: 'audit',

  setup: ->(api) {
    api[:on_diagnostic].call(->(diagnostic) {
      # diagnostics at this module's own level
    })
    api[:report_diagnostic].call({
      level: 'info',
      code: 'module_ready',
      message: "Ready for revision #{api[:get_revision].call}"
    })
  },

  before_evaluation: ->(options) {
    # :type, :feature_key, :variable_key and :context
    options.merge(context: options[:context].merge(plan: 'paid'))
  },

  after_evaluation: ->(evaluation, options) {
    # return a new evaluation to change the result, such as evaluation.merge(enabled: false)
    evaluation
  },

  observe_evaluation: ->(evaluation, options) {
    # count evaluation[:type], [:key] and [:reason], and options[:source]
  },

  bucket_key: ->(options) { options[:bucket_key] },

  # between 0 and 100,000
  bucket_value: ->(options) { options[:bucket_value] },

  close: -> {
    # clean up when the instance closes
  }
}
```

Every evaluation runs four phases, once each: every module's `before_evaluation` in registration order, the evaluation itself, every module's `after_evaluation`, then every module's `observe_evaluation`. That holds for flags, variations, both kinds of variable and a package's evaluations, such as a [schema](#schemas) validation, whose `:type` is `schema` and whose `:key` is the schema's, with no `:feature_key`. A variable evaluation without a `:feature_key` is a global one. Check `:type` before reading or changing the rest.

- `before_evaluation` returns the options to continue with. Return new ones, with a new `:context` to change it, such as `options.merge(context: options[:context].merge(plan: 'paid'))`, and never write into the ones it gets, since one call's evaluations share a context. When one module raises, none of the phase's changes apply, and the evaluation fails with reason `error`, named as asked. Options a module builds itself keep the instance's `:datafile`, `:diagnostics` and `:modules_manager`, whatever it returns for them.
- `after_evaluation` returns the evaluation, or a new one to replace it, never one changed in place, since a package's `:details` may be shared and frozen. It runs only for an evaluation that completes, so it never gets one that failed. One that returns `nil`, or anything but a hash, fails the evaluation.
- `observe_evaluation` sees what the caller gets, errors included, once the evaluation and its dependencies are done. `options[:source]` is `'application'`, `'dependency'` for a read another evaluation asked for, or `'bulk'` for the reads `get_feature_evaluations` and `get_variable_evaluations` make, a child's included, and `options[:context]` is the context after every `before_evaluation`. The evaluation is the caller's own: read it, never change it. What it returns is ignored. One that raises changes nothing, and is reported once per module and datafile as `module_observer_error`, at `error`, while the modules after it still observe. An observer that calls a getter observes that read too, so guard against reading again from inside it.

A module's hooks are read when it is added, so changing the hash it was given afterwards changes nothing. Remove the module and add it again to change them.

A module's code that raises a `StandardError`, a `ScriptError` such as `NotImplementedError`, or a `SystemStackError` fails the evaluation in any phase. `Interrupt` and other signals, `SystemExit`, `NoMemoryError` and a `throw` to your own `catch` pass through, as they stop the work rather than fail one evaluation.

The before evaluation and after evaluation phases each use the module membership at the start of that phase, and the bucket key and bucket value phases each use their own. Adding or removing a module during a phase does not change the iteration already in progress.

If `setup` raises, the module is not registered. The SDK removes the diagnostic subscriptions it made, reports `module_setup_error`, and calls its `close` if it has one.

### Dependency evaluations

[Conditions](https://featurevisor.com/docs/conditions/) and [composition members](https://featurevisor.com/docs/variables/#compose-values) are evaluated through modules too. Their options include `:dependency_of`, naming the requesting evaluation by `type`, `feature_key` and `variable_key`. `:dependency_purpose` is `'condition'` for an eligibility check and `'composition'` for a consumed member value. Direct calls have neither.

When tracking consumed evaluations, skip eligibility checks, not every read with `:dependency_of`, since a variation read through a composition can be an experiment exposure. Within one call, repeated reads with the same inputs and purpose are memoized, so callbacks can run fewer times than there are reads. Return the same result for the same input during one evaluation, and pass values that change through the context. The memo holds for any context, whatever numbers, times, symbols or objects it holds, up to 10,000 values, counting every entry of its hashes and item of its lists, and 64 levels deep. It copies the context once per call and compares it on every dependency read. A larger context is not remembered, so a dependency it reads twice is evaluated, and seen by modules, twice. The same holds when the datafile, the context or the sticky values change while a read is evaluated, on another thread or from a callback such as a module's. The answers are always right.

A dependency is observed as an evaluation of its own, with source `'dependency'`, before the evaluation that asked for it, once for each evaluation that reads it in a call. One that fails is not observed, since its failure fails the evaluation that asked for it.

### Register a module

Pass modules when creating the instance, or add them later:

```ruby
f = Featurevisor.create_featurevisor(
  modules: [audit_module]
)

remove = f.add_module(tracking_module)

# later
remove.call
f.remove_module('audit')
```

### Read the datafile from a module

A package, such as [schemas](#schemas), reads the datafile through the API `setup` receives:

- `api[:get_generation].call` counts what evaluations read: the number grows with every new datafile, context, sticky value and module, before any listener hears of the change. A package that keeps what it worked out keeps this number beside it, and works it out again once the number is another.
- `api[:get_entry].call(section, key)` returns an entry of a section, a top level key besides Featurevisor's own whose value is an object, such as `schemas`, with symbol keys. Treat it as read only. `api[:get_entry_keys]` lists a section's keys.
- `api[:match_conditions].call(conditions, context, options)` answers the package's own conditions with the instance's engine, segments and feature leaves included. `options[:readers]` answer leaves only the package knows, such as `input`, returning `Featurevisor::Conditions.missing_value` for no value. [`valueFrom`](https://featurevisor.com/docs/conditions/#compare-with-another-value) reads either side from them, `{ input: 'email' }`, or from the context and variables as any comparison does, so an attribute compares with a field, and a field with a global variable. A condition that cannot be answered does not match and reports `condition_match_error` or `evaluation_error`, and one the SDK does not know reports `condition_unsupported`.
- `api[:evaluate].call({ type: ..., key: ..., context: ... }) { |scope| ... }` answers for the package's own entry as a getter answers for a flag, through every phase. Every module's `before_evaluation` runs first, with `type` and `key` naming the entry, and the conditions the block answers with `scope.match_conditions(conditions, readers)` read the context the modules leave, in one dependency session. The block returns `{ reason: ..., details: ... }`. The SDK builds the evaluation `{ type:, key:, reason:, details: }`, named by the request whatever a module's options say, runs `after_evaluation` on it, hands it to observers and returns it, so build the package's result from what comes back.
- In `evaluate`, an exception in any phase, the block's own included, or a condition that cannot be answered, such as one reading a dependency cycle, answers reason `error` with the `:error` and one `evaluation_error` [diagnostic](#diagnostics). Once a condition has failed, every later `match_conditions` raises the same failure, and the answer is `error` whatever the block returns, so a block that rescues cannot answer in part. To fail, raise: a block answering no reason, as one written for `read` does, or answering `error`, fails too.
- `scope.read(source)` gives what a condition's `valueFrom` reads, in the same dependency session and with the entry as what asked for it: an attribute as `{ attribute: 'country' }`, or a global variable, or a feature's variable with `feature:`, with its `path:`. A source with no value gives `Featurevisor::Conditions.missing_value`, which differs from `nil`, a null one. A read that fails, such as a variable that reads itself, fails the whole of `evaluate` as a condition does, and only itself in `read`.
- `api[:read].call({ type: ..., key: ..., context: ... }) { |scope| ... }` reads the entry without answering for it, such as describing a form field: `before_evaluation` and the scope as `evaluate` has them, and the block's result returned as it is. No `after_evaluation` runs and nothing is observed, and a condition that fails there does not match and fails only itself. `read` is what `evaluate` was before 4.3.0.

Feature and variable leaves reach modules as dependencies, with `:dependency_of` naming the package's entry. A module with no evaluation callbacks, such as a package's, costs evaluations nothing. A package evaluation's `evaluation_error` reaches every diagnostic subscriber, the asking module's own included.

Package evaluations are experimental, so this API may change in a minor release.

## Schemas

Schemas validate data against the [schemas](https://featurevisor.com/docs/schemas/#validate-application-data) your datafiles deliver, with the instance you already have, and the same rules, messages and conditions as `@featurevisor/schemas` in JavaScript.

Schemas are experimental, so their API may change in a minor release, as in JavaScript. [What stays the same](https://featurevisor.com/docs/schemas/#what-stays-the-same) lists what only a major release changes.

The examples validate `signUp` as [Test the rules](https://featurevisor.com/docs/schemas/mutations/#test-the-rules) shows it whole. It words a few issues itself and gives no field a title. Where an example reads annotations or choices, it adds those of [Schema annotations](https://featurevisor.com/docs/schemas/annotations/), and says so.

### Create a schemas instance

The schemas package is a separate gem, released with the same version as the SDK:

```ruby
gem 'featurevisor-schemas', '~> 4.3'
```

Create it from the SDK instance, never from a child. Call it `s`, as the SDK instance is `f`:

```ruby
require 'featurevisor-schemas'

s = Featurevisor::Schemas.create(f)
```

It holds no copy of the schemas. Every call reads the datafile `f` has now, so a [new datafile](#update-the-datafile) applies at the next validation. Validate once `f` has its datafile, as you would evaluate flags. Compiled schemas are kept until a datafile changes them, and compiling builds nothing from text. Handles are safe to share between threads on MRI, whose execution model the SDK's warm reads rely on too. Reads of what is kept take no lock, so another Ruby implementation is not guaranteed.

### Validate a value

```ruby
value = {
  email: 'user-1@example.com',
  confirmEmail: 'user-1@example.com',
  displayName: 'A',
  country: 'nl',
  accountType: 'personal'
}

result = s.validate('signUp', value)

unless result.valid?
  # show result.issues beside the form's fields
end
```

- `s.validate(key, value)` returns a result with its `issues` and its `value`. It never coerces, fills defaults or strips keys the schema allows.
- `value` is [what was checked](https://featurevisor.com/docs/schemas/#send-what-was-checked), the value as the rules [read it](https://featurevisor.com/docs/schemas/#read-what-people-enter): without what is empty or left out, and with text trimmed. A value they read as it is comes back as it was given, a `Struct` included. One they change comes back as the hashes and arrays the gem works with, with string keys, and the value you gave never changes. A result with issues holds the value you gave.
- `s.valid?(key, value)` returns a boolean, where you need no value back.
- `s.parse(key, value)` returns that same `value`, or raises `Featurevisor::Schemas::Error`, for a controller or a script that wants a value or a stop.
- All three take `context:`, merged over the instance's, for the [conditions](https://featurevisor.com/docs/schemas/mutations/#read-the-context) a schema's rules read.
- A validation runs as the schema's own evaluation, through every [module](#modules) phase, with `type` `schema` and the schema's `key`. Context a module adds reaches every condition, as it does for flags. Its `:reason` is `valid`, `invalid` or `schema_not_found`, and its `:details` hold `valid`, the schema's `hash` and each issue by its `path`, `code` and `mutation`, never a value or a message, all frozen. The validation follows what `after_evaluation` returns: `valid` passes the value, and `error`, or `invalid` with no issues, fails it closed with one `refineError`, worded like any other issue. A condition that fails, such as one reading a dependency cycle, fails the value closed too. Describing a field, its constraints and choices, is a read that nothing observes.
- `s.keys` lists the schemas the datafile has, in name order by code point, and `s.key?(key)` says whether it has one.

A key the datafile does not have [fails closed](#when-validation-fails-closed): every value fails, with one `schemaNotFound` issue, and a `schema_not_found` [diagnostic](#diagnostics) at `warn`, once until the next datafile, for each key. A target that forgot to deliver a schema is noticed rather than letting everything through. A field the schema lacks reports its `schemaNotFound` issue alone, since the schema is there. `s.get` keeps no handle for a key the datafile lacks.

A `Featurevisor::Schemas::Error` has the schema's key in `schema`, its `issues` and `flattened`, the issues by field, so one handler answers every bad request:

```ruby
class SignUpsController < ApplicationController
  # s is a method of your application's that gives its schemas instance
  def create
    value = s.parse('signUp', params.to_unsafe_h)

    render json: create_account(value)
  rescue Featurevisor::Schemas::Error => error
    render json: error.flattened, status: :bad_request
  end
end
```

`s` stands for wherever your application keeps it, such as `Featurevisor.schemas`.

### Read the issues

Every issue has a `message`, a `path` of object keys and array indices, the `code` of the rule that failed, its `params` and the `schema` validated, which write JSON as JavaScript's do:

```json
{
  "message": "Use at least 2 characters",
  "path": ["displayName"],
  "code": "minLength",
  "params": { "minLength": 2, "length": 1, "title": "Display name" },
  "schema": "signUp"
}
```

Validation reports every issue it finds, so a form can mark every field at once. This message is the schema's own, from its [messages](https://featurevisor.com/docs/schemas/#word-the-issues). An issue the schema does not word has a default message in English. It names the path and what it found, such as `Value at "displayName" must be at most 40 characters long (got 41).`, or the field's [title](https://featurevisor.com/docs/schemas/annotations/#title-the-fields) where it has one, `Display name must be at most 40 characters long.`, with the title in `params[:title]` too. An issue whose rule a [mutation](https://featurevisor.com/docs/schemas/mutations/) set names it in `mutation`, and a missing field that tells variants apart names only a mutation that changes which branches there are, by writing the `oneOf` or one of its branches whole, never one inside a branch. `issue.field` gives its path as a form names a field, such as `items.0.name`, which is this SDK's convenience.

| Code                                   | Raised when                                                                          | Params                                                                                                           |
| -------------------------------------- | ------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------- |
| `type`                                 | The value has another type                                                           | `type`, `received`                                                                                               |
| `const`, `enum`                        | The value is not one allowed                                                         | `const`, or `options` and `titles`, or `optionSource`                                                            |
| `minimum`, `maximum`                   | A number is out of range                                                             | The limit and `value`                                                                                            |
| `exclusiveMinimum`, `exclusiveMaximum` | A number is at or past a limit it must stay within                                   | The limit and `value`                                                                                            |
| `multipleOf`                           | An integer is not a whole multiple                                                   | `multipleOf` and `value`                                                                                         |
| `minLength`, `maxLength`               | A string is too short or too long                                                    | The limit and `length`                                                                                           |
| `pattern`, `format`                    | A string has the wrong shape                                                         | `pattern` or `format`                                                                                            |
| `minItems`, `maxItems`                 | An array has too few or too many items                                               | The limit and `count`                                                                                            |
| `uniqueItems`                          | An array repeats an item                                                             | `index` of the first repeat                                                                                      |
| `required`, `additionalProperties`     | A key is missing, or there is one it does not allow                                  | `key`, and `dependentOn`, the key that [brings it](https://featurevisor.com/docs/schemas/#require-keys-together) |
| `oneOf`                                | No branch matches, or more than one does                                             | `matches`                                                                                                        |
| `refine`                               | An `issues` entry matches, or a [check in code](#check-in-code) fails                | `refine`, the entry's key, and the entry's own `params`                                                          |
| `refineError`                          | A check in code raises, a limit has no value, or the schema itself cannot be applied | `refine`, for a check in code                                                                                    |
| `schemaNotFound`                       | The datafile has no such schema or field                                             | `schema`, and `field`                                                                                            |

A list's item without a title of its own takes the nearest list's in its issue's `params[:title]` and default message, and a row's own fields keep their own, or none.

Params keys are JavaScript's, since issues write the same JSON, and they are symbols in Ruby, such as `params[:minLength]`. An issue's `params` hold copies of the schema's own choices and constant, so changing them changes nothing in its rules.

A `required` issue's path is the missing key's, and an `additionalProperties` issue's is the extra key's, so a form shows both beside the field they are about. Where several keys bring a `required` one, the first by name, in order of code points, is named.

`flattened` on a result, and on an `Error`, groups the messages by field, in the shape of Zod's `flattenError`, for showing them without a form library:

```ruby
result.flattened.to_h
# { form_errors: [], field_errors: { 'displayName' => ['Use at least 2 characters'] } }

result.flattened.as_json
# { 'formErrors' => [], 'fieldErrors' => { 'displayName' => ['Use at least 2 characters'] } }
```

Issues, `FlattenedIssues`, `FieldConstraints`, `Option` and `Progress` write JSON as JavaScript's do, with `as_json` and `to_json`, so `render json: result.flattened` sends `formErrors` and `fieldErrors`. A result is not JSON itself, since its `value` is yours: `as_json` on one gives Standard Schema's `{ 'value' => ... }` when it passes and `{ 'issues' => [...] }` when it does not. Readers stay snake case, and `to_h` is as it was.

Validation promises no order. `Featurevisor::Schemas.order_issues` sorts issues as people read the form, by a handle's fields in their [order](#read-annotations), for a summary at the top or for focusing the first field with one:

```ruby
ordered = Featurevisor::Schemas.order_issues(result.issues, s.get('signUp'))

ordered.first.field
```

It returns a new list, and issues at one place keep the order they came in. Give it the handle `with_input` makes for the value when mutations or a choice bring some of the fields. `Featurevisor::Schemas.flatten_issues` flattens any list. Both take any issue with a `path`, so one your server answers with, under a code of its own, goes beside its field like the rest. Build one with `Featurevisor::Schemas::Issue.of(path, code, message)`, where the path is a list or text such as `address.city`:

```ruby
taken = Featurevisor::Schemas::Issue.of(['email'], 'taken', 'That email is registered')

issues = Featurevisor::Schemas.order_issues(result.issues + [taken], s.get('signUp'))

render json: Featurevisor::Schemas.flatten_issues(issues), status: :unprocessable_entity
```

`Featurevisor::Schemas::IssueCode` holds a constant for each code, such as `IssueCode::REQUIRED`, and `Featurevisor::Schemas::RenderAs` one for each answer of `render_as`, such as `RenderAs::SELECT`. They are the same strings the issues and handles carry, and each module lists them in `ALL`.

### Get a handle

A handle is one schema as an object your code holds: it validates, and describes the schema's fields, constraints, choices and annotations for a form. `s.get(key)` gives one:

```ruby
sign_up = s.get('signUp')
```

A handle is stable and reads the current datafile whenever it is used. Keep one for the life of the application, and make a view with `with_input` where you render. Asking `s.get` again for a key gives the same handle, and one with options is made again each time.

| Member                                      | What it is                                                                                                             |
| ------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------- |
| `validate`, `valid?`, `parse`               | As on `s`, without the key                                                                                             |
| `field(path)`                               | The handle of one field, such as `field('displayName')`                                                                |
| `fields`                                    | An object's fields' handles, in [order](#read-annotations), each with its `name`                                       |
| `constraints`, `field_constraints`          | HTML validation attributes, and `field_constraints` by field path on an object, [below](#read-constraints-and-choices) |
| `options`, `field_options`, `option(value)` | Its choices, `field_options` by field path on an object, and one choice by value                                       |
| `render_as`                                 | What its rules say the field renders as, such as `'select'`                                                            |
| `annotations`                               | Its [annotations](#read-annotations)                                                                                   |
| `starting_values(saved)`                    | The values [a form starts with](#start-a-form)                                                                         |
| `from_form_data(data)`                      | A value read from [form data](#read-form-data)                                                                         |
| `with_input(input)`                         | The same handle with an [input](#follow-the-values-typed-so-far), such as the values typed so far                      |
| `excluded?`                                 | Whether the field [does not apply](#leave-out-what-does-not-apply) now                                                 |
| `payload`                                   | With an input, that input [as the rules read it](#leave-out-what-does-not-apply)                                       |
| `progress`                                  | The fields required now, and those [without a value](#show-what-is-left)                                               |
| `reads`                                     | The fields its rules and checks in code read                                                                           |
| `dependents(path)`                          | The fields to [validate again](#validate-again-at-the-right-time) when one changes                                     |
| `version`                                   | Text that changes when the same value could [validate otherwise](#validate-again-at-the-right-time)                    |
| `subscribe { }`                             | A call when `version` [changes](#listen-for-changes)                                                                   |
| `schema_hash`                               | Text the build writes, which changes with the schema or what its conditions read                                       |
| `key`, `path`, `name`                       | The schema's key, and the field's path and own name                                                                    |

`field` takes a field name as form libraries write it: `address.city`, `items.0.name` or `items[0].name`, and `items[].name` for every item alike, or a whole number as a row's index, `field('items').field(2)`. A key a path would read otherwise, one that holds a dot or a bracket, is empty or `*`, or is digits that read as an index, is quoted in brackets as a JSON string, `labels["member.joined"]`, and the reader takes escaped quotes and a `]` inside quotes. Every path the package writes is written that way, an issue's `field`, the keys of flattened issues, `reads`, `dependents`, `progress`, the keys of constraints and choices and a form's messages, so each reads back through `field` as the same field. It follows references, and goes into a nullable object and the [branches one field tells apart](https://featurevisor.com/docs/schemas/#tell-objects-apart). It stops at any other `oneOf`. A field's handle reports issues with paths relative to the field, and a path the schema lacks fails closed with `schemaNotFound`.

Form libraries validate an empty field by passing no value, and Ruby has none apart from `nil`. So a field's handle reads `nil` as the rules read it, as missing, as [Count an empty input as missing](https://featurevisor.com/docs/schemas/#count-an-empty-input-as-missing) says, unless the field says `blank: value`. `sign_up.field('taxId').validate(nil)` passes, `sign_up.field('displayName').validate(nil)` reports `required`, since `signUp` requires a display name, and `sign_up.field('password').validate(nil)` reports `type`, since its `blank: value` keeps null as a value, which is not text.

Before the datafile has arrived, or when its target does not deliver the schema, `schema_hash` is `nil`, so a form can wait for it. It is not named `hash`, since every Ruby object has a `hash` that must be a number.

The types are named as JavaScript names them, without the `Schema` prefix the module already says: `Result`, `Issue`, `Option`, `Progress`, `Handle`, `FieldConstraints`, `FlattenedIssues` and `Error`. `Issue#field`, `FieldConstraints#attributes`, `Option#title` and `info.read(path)` in a check are this SDK's conveniences, which JavaScript does not have.

### Read constraints and choices

`constraints` are named after HTML attributes, so a view spreads them onto an input:

```ruby
sign_up.field_constraints.transform_values(&:as_json)
# {
#   'email' => { 'required' => true },
#   'confirmEmail' => { 'required' => true },
#   'displayName' => { 'required' => true, 'minLength' => 2, 'maxLength' => 40 },
#   'password' => { 'minLength' => 8 },
#   'country' => { 'required' => true },
#   'accountType' => { 'required' => true },
#   'taxId' => {},
#   'referredBy' => { 'minLength' => 2 },
#   'invites' => { 'multiple' => true },
# }

sign_up.field('displayName').constraints
# required: true, min_length: 2, max_length: 40

sign_up.field('displayName').constraints.attributes
# { required: true, minlength: 2, maxlength: 40 }, for a view
```

- `required`, when the key is required, so an input left empty fails. A key `required` lists counts, whether or not `properties` holds it, so an object with `additionalProperties` only, or none at all, still reports each missing key as `required`
- `min_length` and `max_length`, from the same rules on a string
- `min` and `max`, from a number's limits, so an `integer` with `exclusiveMinimum: 0` has `min` of 1
- `step`, for an `integer`: its `multipleOf`, or 1. A `number` has none, and a number input without one takes whole steps, so write `step="any"` before the attributes
- `multiple`, for an array, such as a multiple select, with its `min_items` and `max_items` where it has them, so a form can stop adding rows at the limit and count them

An input left empty fails only some fields. A nullable field reads it as `nil`, an unchecked box as `false` and an array with nothing chosen as `[]`, so those leave `required` out. `pattern` is left out too, since browsers compile patterns their own way, and validation still checks it.

`options` lists a field's choices in the order of its rules, each with what its [annotations](https://featurevisor.com/docs/schemas/annotations/#label-the-choices) say, and `option(value)` finds one, for showing a value saved earlier. With the choices that [Give choices their own fields](https://featurevisor.com/docs/schemas/annotations/#give-choices-their-own-fields) gives `country`:

```ruby
country = sign_up.field('country')

country.options.map(&:fields)
# [
#   { 'title' => 'Netherlands', 'flag' => 'nl', 'region' => 'benelux', 'value' => 'nl' },
#   { 'title' => 'Germany', 'flag' => 'de', 'region' => 'dach', 'value' => 'de' },
#   { 'title' => 'Belgium', 'hidden' => true, 'value' => 'be' }
# ]

country.option('nl').title # 'Netherlands'
country.option('fr')       # nil
```

A field without choices has none, so `sign_up.field_options['country'] || []` is safe, and a schema the datafile lacks has no constraints and no choices, so a form renders before its datafile arrives.

`render_as` answers the switch every generic form writes, from the field's rules alone:

| `render_as`             | From                                              |
| ----------------------- | ------------------------------------------------- |
| `'text'`                | `type: string`, or a nullable one                 |
| `'date'`, `'date-time'` | A string with that `format`                       |
| `'version'`             | A string with `format: semver`                    |
| `'number'`              | `type: integer` or `type: number`                 |
| `'boolean'`             | `type: boolean`, or `const: true`                 |
| `'select'`              | Any other `enum`, `const` or `oneOf` of constants |
| `'multiselect'`         | An array whose items are choices                  |
| `'object'`, `'list'`    | An object, or any other array                     |

Any other `oneOf` has no `render_as`, and the handle answers `nil`. Your own annotation, such as `input: select`, still wins over it.

### Read annotations

A handle's `annotations` are its node's own, with symbol keys, and `fields` gives an object's fields in its `order`. With the annotations of [Schema annotations](https://featurevisor.com/docs/schemas/annotations/):

```ruby
sign_up.annotations[:title]                      # 'Create your account'
sign_up.field('email').annotations[:placeholder] # 'user-1@example.com'
sign_up.field('country').annotations[:default]   # 'nl'

sign_up.fields.map(&:path)
# ['displayName', 'email', 'country', 'accountType', 'address', ...]
```

The three fields `order` lists come first, and the rest follow in name order by Unicode code point, as in every SDK.

Each field from `fields` is the handle `field` gives, with its own `name` and its `path`, the name form libraries, issues and `flatten` all use. An object field's `fields` follow its own [`order`](https://featurevisor.com/docs/schemas/annotations/#order-nested-fields), a referenced schema's included, and a handle from `with_input` follows the mutations that [change it](https://featurevisor.com/docs/schemas/annotations/#change-the-order-by-condition). `readOnly: true` on an object, its own, beside a reference or from a mutation, makes every field inside it read only, as `excluded` reaches the fields inside an object. A field or schema the datafile lacks has no annotations, `{}`. [Schema annotations](https://featurevisor.com/docs/schemas/annotations/) writes them.

### Start a form

`starting_values` gives the values a form starts with, each field's [`default`](https://featurevisor.com/docs/schemas/annotations/#start-a-field-with-a-value), and `starting_values(saved)` puts a saved record's own values over them:

```ruby
sign_up.starting_values
# { 'country' => 'nl' }

sign_up.starting_values({ 'id' => 7, 'displayName' => 'Ada', 'accountType' => nil })
# { 'displayName' => 'Ada', 'country' => 'nl' }
```

- A key the schema does not have is left out, such as the record's `id`, since it would fail the whole form.
- A field saved as `nil` starts empty, never from its default, so nobody's cleared answer comes back. A record saved as `nil` is no record, and starts from the defaults.
- A default follows the [mutations](https://featurevisor.com/docs/schemas/mutations/) that match, in the context and for the values the form starts with. Pass `context:` for another context.
- `sign_up.field('invites[]').starting_values` is what a new row of a list starts with.
- An object the object around it does not require, and nothing was saved for, is left out even where defaults inside it would fill it, so an optional group starts only from a saved record. The object's own handle starts with its defaults. One saved with no value at all, such as `{}` or only blank text where its fields say `blank: absent`, is one nothing was saved for, and one that holds only excluded values keeps them, since an excluded field starts with its value for when it applies.

It checks nothing and changes nothing you give it, though the values you saved come back as they are. What it returns for defaults has string keys and shares nothing with the datafile. Before the datafile has arrived it gives `{}`.

### Follow the values typed so far

Without an input, a handle's constraints and choices apply only the mutations whose conditions read none, answered with the instance's context. `with_input(input)` gives the same handle with an input, such as a form's values, and the [mutations](https://featurevisor.com/docs/schemas/mutations/) that match it applied. A tax ID then shows as required once a business account is chosen, before anything is sent:

```ruby
values = {
  accountType: 'business',
  country: 'nl'
}

sign_up.field('taxId').constraints.required                    # false
sign_up.with_input(values).field('taxId').constraints.required # true
```

Every member follows the input, at every depth: `constraints`, `options`, `render_as`, `annotations`, `fields` and `field`. `with_input` on a field's handle from a view keeps the view's whole input and puts the new value at that field, so the mutations of the objects around it still read the rest. A field's handle from a view validates its value in that place, with the `issues` entries of the objects above it that are about the field or lie inside it, judged on the whole input and reported at a path that starts at the field. Outside a view a field has no input to judge those entries on.

A limit looked up by another field waits while that field has no value, null included: the form is not filled in yet, so the keyword is left out and nothing is reported, whatever `ifMissing` says, unless it gives a `value`, which is used.

A mutation whose conditions read the input applies only in a view. Make one where you render rather than keeping one. A view follows the instance's context too, so after `f.set_context({ plan: 'paid' })` its `constraints` give the display name a `max_length` of 80, from the `longerNames` mutation. `reads` lists the fields that the conditions of a handle's mutations and issues read, so a form can render again only when one of them changes. For `signUp`, that is `['accountType', 'country', 'confirmEmail', 'email', 'displayName', 'invites[].admin']`.

### Leave out what does not apply

A field the schema [excludes](https://featurevisor.com/docs/schemas/#leave-out-what-does-not-apply) stays in `fields`, so your form chooses whether to hide it or keep its place. `excluded?` says which, and `payload` is the input as the rules read it. `signUp` leaves the tax ID out of a personal account:

```ruby
view = sign_up.with_input({
  email: 'user-1@example.com',
  displayName: 'Ada',
  accountType: 'personal',
  taxId: 'NL123456789B01'
})

view.fields.reject(&:excluded?).map(&:name)
# every field but taxId

view.payload
# { 'email' => 'user-1@example.com', 'displayName' => 'Ada', 'accountType' => 'personal' }
```

`payload` also leaves out what is empty and trims what the schema trims, and the fields of a variant the input has not chosen. An optional object that holds no value once read is not there, so a group nobody filled in asks for none of its fields, and a value that is `false` or `0` is a value. A list's rows and an open object's values are never absent. It validates nothing, so it suits a draft. It is `nil` outside a view, and it is the cached value, so copy it before changing it.

To send or store a value, use what `validate` or `parse` returns, which leaves out the same and passed every rule, as [Send what was checked](https://featurevisor.com/docs/schemas/#send-what-was-checked) explains. Nothing checks an excluded field, and a request can hold anything in one, so never store the body itself.

### Show what is left

`progress` lists every field required now, and those of them without a value, for "2 of 6 filled" or a list of what is missing. It follows the values, inside the objects and rows they hold, and validates nothing:

```ruby
progress = sign_up.with_input({
  accountType: 'business',
  displayName: 'Ada'
}).progress

progress.required # ['email', 'confirmEmail', 'displayName', 'country', 'accountType', 'taxId']
progress.missing  # ['email', 'confirmEmail', 'country', 'taxId']
```

`progress` counts the fields that take a value, never an object: a required object's own required fields count instead, whether it holds a value yet or not. A field is missing when it has no value, when it is a list with nothing in it, or when its value is no longer one of its choices, those a keyword reads included, such as a list a lookup gives for the country chosen. Within an object, the fields come in the order `required` lists them, then those `dependentRequired` brings, then what the fields hold, by field name in order of code points, rows by index, and an open object's other keys by name. A schema that holds itself counts at every depth the values reach.

### Validate again at the right time

One field's change can make another wrong. `dependents` gives the fields to validate again when a field changes, whether or not the rules that read it match now, so a form checks those and no others:

```ruby
sign_up.dependents('accountType')    # ['taxId']
sign_up.dependents('email')          # ['confirmEmail', 'displayName']
sign_up.dependents('invites.2.admin') # ['invites.2.name']
```

A row's field gives that row's fields, and a key of an object that takes any key gives that key's, so `labels.nl.text` answers `labels.nl.note`.

What a [check in code](#check-in-code) or an [option source](#options-from-your-application) says it reads is in `reads` too, and the field it checks is one of their dependents. So a city looked up by country is looked up again when the country changes.

`dependents` keeps one promise: validate the field that changed and those it names, and every issue is right again. Some of the names can surprise:

| When this changes                    | This is a dependent                           | Why                                                 |
| ------------------------------------ | --------------------------------------------- | --------------------------------------------------- |
| `lines.0.qty`                        | The field of a check that reads `lines`       | What is inside a list or a group is part of it      |
| `other.city`                         | A field required while `other` exists         | Filling in the city makes the group exist           |
| `address.city`, in an optional group | `address.zip`, which the group requires       | A group nobody filled in requires nothing           |
| `tags.0`                             | `tags`, when its items may not repeat         | The list holds that issue, not the item             |
| `country`, which sets postcode rules | The field of a check that reads the postcode  | A check waits while a field it reads is malformed   |
| `invites.0.email`                    | `invites[].email`, checked for a unique email | A check's field keeps its `[]`, for every other row |
| Any field                            | `''`, when a check has no path                | It judges the whole value                           |

It names what reads the field itself first, then what reads the groups around it, the nearest first, then what reads the fields inside it, and last the fields of checks in code. It leaves out the fields at or inside the one that changed, since validating it covers them.

The rules can change while a form is open too. `version` changes when the same value could validate otherwise: with a datafile that changes the schema, and with what its rules read from the context or the sticky values, such as a limit your application fetched late. It is the schema's hash and a digest of what those reads answer, so a context change that changes none of them, such as a locale nothing reads, keeps it, and it holds no attribute's value in clear. A datafile set with the same revision, as tests often do, is a new datafile all the same: a segment, a flag or a variable it changes changes the version, and what a handle describes follows. Validate again when it does:

```ruby
order = s.get('order')
before = order.version

f.set_context({ depositLimit: 500 })

order.version == before # false
```

### Choose the messages

`messages:` on `create` words every schema's issues, per code, as a template or a lambda of the params:

```ruby
s = Featurevisor::Schemas.create(
  f,
  messages: {
    required: 'This field is required',
    maxLength: ->(params, info) { "#{params[:length]} of #{params[:maxLength]} characters" }
  }
)
```

A `messages:` argument to `s.get` words one form, in the shape a schema's [messages](https://featurevisor.com/docs/schemas/#word-the-issues) take. Keep the handle for the life of the application:

```ruby
leaderboard_sign_up = s.get('signUp', messages: {
  displayName: {
    maxLength: 'Names on the leaderboard fit {maxLength} characters'
  }
})
```

An issue about a value of an open object carries its key as `params[:key]`, never over a `key` the issue has of its own, so a message can name it. A key an open object requires, which `properties` does not list, is worded by its own key in `messages`, and its value's rules by `'*'`, alike when the whole value is validated and when a field's handle validates the key, and a form's messages win over the schema's.

A key that holds a map is a field's path, as `field` reads one, so `'address.city' => { required: 'Which city?' }` words the same field as `address: { city: { required: 'Which city?' } }`, and an item is `[]` at any index. A key that holds a message is an issue code.

For each issue, the first of these that words it wins:

1. A check in code's own message, then the form's.
2. The schema's own, and then the `message` of its [issues](https://featurevisor.com/docs/schemas/#issues) entry.
3. The application's, from `messages:` on `create`.
4. The default, in English.

`translate:` on `create` gets each issue, with the message chosen and a `MessageInfo` that holds the context, and returns what the issue says, or `nil` to keep it. It runs last, once mutations have named the issues whose rules they set or changed, so it sees `issue.mutation`.

With translations, a project writes every message as text or every one as a key, and `messages:` holds keys, such as `errors.required`, that `translate:` turns into text:

```ruby
s = Featurevisor::Schemas.create(
  f,
  messages: {
    required: 'errors.required',
    pattern: 'errors.pattern'
  },
  translate: ->(issue, info) { I18n.t(issue.message, **issue.params, locale: info.context[:locale]) }
)
```

A key reaches `translate:` as written, since the package fills a message's `{placeholders}` and changes nothing else, and the last step hands a key on unchanged when it answers `nil`. Titles and choices' titles can be keys too, which your components translate as they render them, as [Rendering forms](https://featurevisor.com/docs/use-cases/rendering-forms/#use-translation-keys) shows. An issue's `params[:title]` and `params[:titles]` hold them as written, so translate those keys before a message names them.

### Check in code

Some checks need your application, such as whether a display name is taken. Give them to a handle in `refine:`, each a `Refinement` with a `key` and a `check`, and the `path` it checks, a `message` and `reads` as it needs them:

```ruby
sign_up = s.get('signUp', refine: [
  Featurevisor::Schemas::Refinement.new(
    key: 'nameAvailable',
    path: 'displayName',
    check: ->(display_name, info) { !User.exists?(display_name: display_name) },
    message: 'That display name is taken'
  )
])

result = sign_up.validate(value)
```

- `check` gets the value at its path, and `info` with the whole `input` and the `context`, where `info.read('country')` reads another field. It returns `true` when the value passes. Both values are as the rules [read them](https://featurevisor.com/docs/schemas/#read-what-people-enter), so a check never sees an empty or excluded field.
- `input` is the whole value on the schema's handle, and the field's own value on a field's handle, such as `sign_up.field('displayName')`. A field's handle from [`with_input`](#follow-the-values-typed-so-far) is the exception: its checks get the whole input, with the field's value in its place.
- It runs after the schema's rules, and only when nothing at or inside its path has an issue already, so a name that is too short never reaches your database.
- Without a `path`, the check gets the whole value, and runs only when the value has no issue at all. `reads` names other fields whose issues hold it back too, such as `items` for a check of an order's total.
- A check passes with `true` and fails with `false` or a hash with `params`, which join its issue's and fill its message, never over `refine` or `title`: `{ params: { suggestion: 'ada2' } }` fills `{suggestion}`.
- The checks that reach one place run in order, an option source's lookups first and then the refinements, and stop at the first that fails, so a typo one finds is never sent to the service the next asks.
- A check runs only for a field the value's rules have now, under the mutations that match, so none runs for a field of a variant the context does not offer, as none runs behind a rule issue.
- A field's handle runs a check with `reads` only when every field it reads is inside that field, since the handle holds nothing else. A check of `emergencyContacts` that reads `emergencyContacts[].primary` runs on `sign_up.field('emergencyContacts')`. On the handle of one row, `[]` names the other rows, so it does not. A check that reads another field runs on the schema's handle, and on a field's handle from [`with_input`](#follow-the-values-typed-so-far), which holds the whole input.
- The params a check gives hold JSON values only: text, finite numbers, booleans, `nil`, and lists and hashes of them. Any other value, such as a `Time`, fails the check closed as a check that raises does, with `refineError` and `schema_check_error`, whose error names the param.
- An error the application's own code raises while an issue is worded, a message function or the translator, reaches whoever validates, for a rule's issue and a check's alike, and never becomes an issue or a `schema_check_error`.
- A field only a mutation adds has its title in a check's issue too.
- On the schema's handle, what its checks and option sources name in `reads` joins `reads`, and each such read lists the check's field among its `dependents`. A check reads every row its `reads` name, so that field keeps its `[]`, and a check that reads its own field across rows, such as a unique email, makes `invites[].email` a dependent of each row's email. `dependents` gives the same frozen list while it says the same.
- Its issue has `code` `refine` and `params[:refine]` `'nameAvailable'`, with the field's title. A check that raises gives `refineError`, and validation fails closed, with a [`schema_check_error`](#schema-diagnostics) diagnostic that carries the error.
- Checks run in order, synchronously, since Rails, Sinatra and Hanami all validate on the request thread. There is no waiting handle, so no check can leave a call unanswered.

What a handle checks is fixed when it is made. A check runs once for every row or value its path reaches, one after another, so a list of 1,000 rows calls it 1,000 times. A check that calls a service can keep its answers by value. On a server, give the same key its own `check`, such as a database lookup, so its issue matches the browser's.

### Options from your application

Some lists only your application can answer for, such as cities for a `city` field, as [Rendering forms](https://featurevisor.com/docs/use-cases/rendering-forms/#suggest-choices-from-your-api) adds. Give a handle an `OptionSource` in `option_sources:`, with a `key`, a `path` and a `search`, a `lookup` or both:

```ruby
cities = Featurevisor::Schemas::OptionSource.new(
  key: 'cities',
  path: 'city',
  reads: ['country'],
  search: ->(query, info) { City.where(country: info.read('country')).search(query).map(&:name) },
  lookup: ->(city, info) { City.find_by(country: info.read('country'), name: city)&.then { |found| { title: found.name } } },
  message: 'Choose a city from the list'
)

sign_up = s.get('signUp', option_sources: [cities])
city = sign_up.with_input({ country: 'nl' }).field('city')

city.search('am').map(&:value)
# ['Amsterdam', 'Amersfoort']

city.lookup('Utrecht').title
# 'Utrecht'
```

- `search(query, info)` returns choices shaped like `options`, or values alone. A handle's `search` passes it the values given to `with_input`, so the cities follow the country, and it gives `[]` on a field without a source that searches. `can_search?` says whether a field has one.
- `lookup(value, info)` returns the choice for a value, `true` when it carries nothing more, or `nil` when there is none. A handle's `lookup(value)` returns the schema's own choice first, then the source's, for showing a value saved earlier.
- Validation runs `lookup` as a [check in code](#check-in-code): after the schema's rules, only for a value that is there, and not while a field `reads` names has an issue. A field's handle from `with_input`, such as `sign_up.with_input(values).field('city')`, runs it with the whole input, so a field checked as the user types is looked up too. A value it cannot find has code `enum` and `params[:optionSource]` `'cities'`, worded by `message`, and otherwise `Value at "city" is not one of its choices.` A lookup that raises gives `refineError` and `schema_check_error`, as a check does.

A field whose schema lists its own choices validates against them first, so a lookup only sees a value they allow. On a server, give the same key a `lookup` against your database, so its issue matches the browser's.

### Read form data

A form posted to a server arrives as text. Validation never coerces, so read it by the schema's types first. `from_form_data` takes a hash of names to arrays of texts, as `CGI.parse` gives, an array of name and text pairs, as `URI.decode_www_form` gives, which keeps the order a browser posted them in, or the raw `application/x-www-form-urlencoded` body as a string, which it reads in the order posted. Any other input raises `ArgumentError`:

```ruby
value = sign_up.from_form_data(request.raw_post)
result = sign_up.validate(value)
```

A raw body is decoded as a browser's `URLSearchParams` does: a plus is a space, a bad escape stays as written, bytes that are not UTF-8 read as U+FFFD, and an empty pair names no field.

| Form data                                                    | Value                                                  |
| ------------------------------------------------------------ | ------------------------------------------------------ |
| Names such as `address.city` or `items.0.name`               | Nested hashes and arrays                               |
| A name given several times, or `tags[]`                      | An array, for an array field                           |
| An empty string                                              | Missing, or `nil` for a nullable field that is no list |
| An `integer` field                                           | The integer its digits spell, or the text              |
| A `number` field                                             | The decimal its text spells, or the text               |
| A number too large to hold, such as an ID                    | The text, which the field's type refuses               |
| An empty item named by its index                             | An empty string, keeping its place                     |
| `on` or `true` in a `boolean` field                          | `true`                                                 |
| `false`, or a box left unchecked                             | `false`, as a checkbox sends nothing                   |
| A name the schema does not describe                          | Left out, such as a submit button's                    |
| A required list with nothing chosen                          | `[]`, as a multiple select sends nothing               |
| A row of objects with every input empty                      | `{}`, so later rows keep their indices                 |
| A name with a `__proto__`, `prototype` or `constructor` step | Left out                                               |

```ruby
sign_up.from_form_data(
  'email=user-1%40example.com&accountType=business&country=nl&invites.0.email=a%40b.co&invites.1.email=&submit=Sign+up'
)
# {
#   'email' => 'user-1@example.com', 'accountType' => 'business', 'country' => 'nl',
#   'invites' => [{ 'email' => 'a@b.co', 'admin' => false }, { 'admin' => false }]
# }
```

Unchecked boxes and empty required lists read this way at every depth, inside a required object no input names too. An optional object no input names stays absent, whatever it requires, as a form that never opened it leaves it. So a form that sends nothing for the `notifications` of [Rendering forms](https://featurevisor.com/docs/use-cases/rendering-forms/#add-a-group-and-a-list) has no `notifications`, and one that ticks a box in it reads the other as `false`. Text a field cannot take, such as `yes` for a boolean, stays text, and validation reports its `type`. A list's rows come in index order and are numbered from 0, so a form that removed a row reads the rest in order, and a far index is one row, since every row posted stays and rows are never more than the names posted. Rows that `[]` or a name given again add come after them, in the order posted.

An `integer` reads a sign and digits with white space around them aside, so `55.000` or `1e3` stay text its type refuses. A `number` reads a decimal, with a point and an exponent as number inputs post them. A key that holds a dot is quoted in brackets, `labels["member.joined"]`, as `field` takes it.

Where the schema has mutations or variants, `from_form_data` reads again under a view of what it read, starting from the handle's own place with no input, until a reading comes back that it has read before, at most ten times. Each reading finds a name's field as validating walks to it, so a row and an open object's value are read under the mutations their own value brings, found by the place the row has once its list is numbered from 0, and a field several variants share is read by the variant the value chooses: `0042` stays text for a bank, and is 42 for a card. An all empty row of nullable objects is kept, the keys of an object that allows any value read as text, and only a box, a field that renders as `'boolean'`, reads a missing answer as `false`, so a yes or no question that allows `true` and `false` stays missing. Pass `context:` for the conditions that read it, as `sign_up.from_form_data(body, context: { accountType: 'business' })`.

Rack and Rails parse names with brackets, such as `items[][name]`, into nested hashes before your code sees them. That is no input for `from_form_data`, which reads the names as posted. Read the posted body, as `request.raw_post` above, or pass a controller's `params` straight to `validate` when its keys are already the schema's.

### Validate on the server

`parse` answers a request with the value as the rules read it, or an `Error`, whose `flattened` gives the issues by field, as [Create a schemas instance](#create-a-schemas-instance) showed. The handler gets [what was checked](https://featurevisor.com/docs/schemas/#send-what-was-checked), without any field the schema leaves out, whatever the request sent.

A rule changed in your project reaches the browser and the server at their next datafile, so the two never disagree. A schema's conditions read the instance's context, which has no request in it. So a schema whose conditions read who is asking, such as `longerNames` reading `plan`, needs the request's context: pass it as `context:` of `parse`, as `s.parse('signUp', body, context: { plan: current_user.plan })`.

### Listen for changes

Code without hooks, such as a view component, renders again from `subscribe`, which calls its block when the handle's `version` changes, a context or sticky value its rules read included as well as a datafile, and returns a lambda that stops it. A change to a schema it references counts. So does a change to a segment, flag or global variable its conditions read, such as `payingAccounts` or `strictNames`, since a schema's `schema_hash` covers them:

```ruby
country = s.get('signUp').field('country')

stop = country.subscribe { render_choices(country.options) }
```

A datafile that changes none of these calls nothing. `s.close` stops every listener the instance started and removes its module from the Featurevisor instance.

JavaScript also has `formAction`, which answers a form posted to a server action, and generated types per schema. Neither has a counterpart in this SDK.

### Values in other shapes

A value can be hashes with string or symbol keys, arrays and primitives, or a `Struct`. A number that is `NaN` reads as an empty one.

- Every number is read as a double, as in JavaScript. An `Integer` too large for one is not finite, so it fails `type`, and two integers a double cannot tell apart are the same, so `9007199254740992` and `9007199254740993` repeat. A `BigDecimal` or a `Rational` is not a number here and fails `type`, so pass a `Float`.
- A symbol key is read as its text. A hash holding both `:name` and `'name'` raises `ArgumentError` rather than let one hide the other.
- Text in another encoding is converted to UTF-8. An invalid byte counts as one character, matches no `pattern`, and never raises. A key no schema can hold is a key the schema does not have.
- A value that is plain already, with string keys and valid UTF-8, is read as given and never copied. The value you give is never changed.

A request cannot make validation do unbounded work. These bounds hold in every SDK:

- A name in form data has at most 256 steps, and a longer one is left out.
- A path that names a row more than 1,024 past the end of a view's list places nothing, and the field validates on its own.
- Validation follows at most 128 references inside one another.
- A field path of more than 256 steps is validated alone and has no dependents.
- In a fiber, which has a smaller stack than a thread, a value or a path nested more than 32 deep is read on a new thread, so the fiber answers as a thread does. That thread is given the fiber locals, the thread variables and the Rails execution state of the caller. A value nested deeper than a thread holds fails closed with `refineError`.
- A handle keeps at most 1,024 field handles, and an instance reports at most 1,024 missing keys before it starts again.

### Patterns

Schema patterns are JavaScript regular expressions with the `u` flag, and they mean the same here: `^` and `$` are the start and end of the value, `\s` is JavaScript's whitespace, and `.` reads an emoji as one character, as lengths do. Trimming and blank text use the same white space `\s` matches, which `String#strip` does not: it leaves out U+00A0 and U+FEFF and takes a null character. A pattern that does not compile with `u`, such as `[a-z\_]`, fails every value, as does a `type` the package does not know, which reports a `type` issue.

### When validation fails closed

A schema that cannot be applied fails the values it covers rather than letting them through, with the issue [Read the issues](#read-the-issues) lists for it, and says why in a diagnostic.

A mutation's operations apply in order, and each must reach what it changes: every part of its path is there once the operations before it have applied, but for a `set` that adds a key to an object or an item at a list's end, and a path past a reference must reach into that use of the schema. An operation that reaches nothing, such as a `set` under a field that is not there, an `append` to a list that is not there or a `remove` past a list's end, cannot be applied, and the value fails closed at the node with `refineError` and one `schema_mutation_error`, where a view keeps the node as it is. Lint refuses such a mutation, so only a datafile lint never checked holds one.

A node whose mutations' or issue entries' conditions hold a construct the SDK does not read, such as an operator or a key from a newer release, fails closed too, with `refineError` and `schema_keyword_unsupported`, since such conditions would not match and a rule that tightens what the node accepts would let through what it refuses. The SDK's module API answers which construct, through `find_unsupported_condition(conditions, { readers: readers })`.

#### Schema diagnostics

A schemas instance reports through the same [diagnostics](#diagnostics), so a schema that fails values closed shows up where flags' errors do:

| Code                         | Reported when                                                                                                                                                                                                                                                                                                                              |
| ---------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `schema_not_found`           | A key the datafile does not have is validated, at `warn`                                                                                                                                                                                                                                                                                   |
| `schema_pattern_unsupported` | A pattern does not compile                                                                                                                                                                                                                                                                                                                 |
| `schema_mutation_error`      | A mutation cannot be applied, because an operation is refused or its path reaches nothing, with the error in `original_error`                                                                                                                                                                                                              |
| `schema_reference_depth`     | A value nests a schema's references to itself more than 128 deep                                                                                                                                                                                                                                                                           |
| `schema_check_error`         | A [check in code](#check-in-code) or a lookup fails, with its error                                                                                                                                                                                                                                                                        |
| `schema_read_missing`        | A [limit read from elsewhere](https://featurevisor.com/docs/schemas/mutations/#read-limits-from-elsewhere) has no value, and no `ifMissing`                                                                                                                                                                                                |
| `schema_read_invalid`        | A limit reads a value it cannot use, such as text for a `maximum`                                                                                                                                                                                                                                                                          |
| `schema_keyword_unsupported` | The schema has a rule or a `format` this release of the package does not know, which a newer package wrote, or conditions with a construct the SDK does not read, such as an operator from a newer release, under `keyword: 'conditions'` with the `construct` in its details. Upgrade the gem, or keep it out of what the target delivers |
| `schema_read_skipped`        | `ifMissing: skip` let a value pass without its limit, at `debug`                                                                                                                                                                                                                                                                           |

Each but the last fails the value closed, with the issue [Read the issues](#read-the-issues) lists for it. They are reported once until the next datafile, for each schema and what went wrong in it. `schema_read_skipped` is reported every time, so telemetry can count what passed without its limit. `schema_pattern_unsupported` holds only the `pattern` and is reported once for each pattern. The `schema_check_error` `details` hold `schemaKey`, `check`, the check's key, and `path`, the check's path as written or an empty string. The `schema_reference_depth` message reads `Schema "tree" fails the value closed, since its references nest more than 128 deep in the value, or come back to it at the same value.`

## Close

`close` removes event listeners and closes modules, on the instance and on a child. Closing twice does nothing more:

```ruby
f.close
```

Ruby collects unreachable cycles, but an instance your application still references stays alive, so close instances and children when you are done with them.

## OpenFeature

The OpenFeature provider is published as a separate gem. This keeps OpenFeature code and dependencies out of applications that only use the Featurevisor SDK.

The provider currently requires Ruby 3.4 or newer because that is the minimum version supported by the official OpenFeature Ruby SDK.

Install the provider:

```ruby
gem "featurevisor-openfeature", "~> 4.0"
```

It installs the matching `featurevisor` gem and the official `openfeature-sdk ~> 0.6.5` dependency. The provider requires Ruby 3.4 or later, while the separate base gem supports Ruby 3.0 or later without OpenFeature. The provider and base SDK deliberately share the same version, and the provider requires that exact Featurevisor version.

```ruby
require "featurevisor/openfeature_provider"

provider = Featurevisor::OpenFeatureProvider.new(
  datafile: datafile_content,
)

OpenFeature::SDK.configure do |config|
  config.set_provider_and_wait(provider)
end

client = OpenFeature::SDK.build_client
enabled = client.fetch_boolean_value(
  flag_key: "checkout",
  default_value: false,
  evaluation_context: OpenFeature::SDK::EvaluationContext.new(targeting_key: "user-4"),
)
```

Use `checkout` for a flag, `checkout:variation` for its variation, `buyButton:label` for its `label` variable, and `variable:supportEmail` for a global variable. Boolean variables use the boolean resolver. Arrays, hashes, and JSON variables use the object resolver.

OpenFeature's targeting key maps to `userId` by default. `targeting_key_field`, `key_separator`, `variation_key`, and `global_variable_prefix` can customize the mapping. The global variable prefix defaults to `variable` and cannot contain the separator.

Pass Featurevisor initialization options to the provider to configure the instance it owns:

```ruby
provider = Featurevisor::OpenFeatureProvider.new(
  datafile: datafile_content,
  targeting_key_field: "accountId",
  key_separator: "/",
  variation_key: "$variation",
)
```

Reuse an existing Featurevisor instance:

```ruby
f = Featurevisor.create_featurevisor(datafile: datafile_content)
provider = Featurevisor::OpenFeatureProvider.new(featurevisor: f)
```

The caller owns an instance passed this way. Provider shutdown does not close it. Call `f.close` when every consumer is finished with it. When the provider creates the instance from options, the provider owns and closes it. If both are supplied, `featurevisor` takes precedence over the options hash.

An invalid initial datafile in an owned instance fails `set_provider_and_wait` with a provider initialization error carrying `PARSE_ERROR`, independently of `log_level`. A valid datafile update clears the error and emits readiness. Shutdown removes provider subscriptions and closes only an owned instance.

Root `conditions_unmet` outcomes map to OpenFeature `DISABLED`. Composed values and matched overrides map to `TARGETING_MATCH`. The provider does not decode composed JSON values again.

See the [OpenFeature provider guide](https://featurevisor.com/docs/sdks/openfeature/) for resolution reasons, errors, metadata, tracking, lifecycle, and providers for other languages.

## CLI usage

After adding the gem to your Gemfile as shown in [Install](#install), install it with:

```bash
bundle install
```

Use `bundle exec featurevisor` for a bundled installation, `featurevisor` for a global gem installation, or `bin/featurevisor` from this SDK repository.

The native test runner requires Node.js 24 or later. Install the Node.js CLI in your Featurevisor project:

```bash
npm install --save-dev @featurevisor/cli@^4.0.0
```

The native CLI provides `test`, `benchmark` and `assess-distribution`. Use the Node.js CLI for authoring commands such as `init`, `lint` and `build`. Native commands delegate project parsing, test listing, matrix expansion and datafile generation to `npx featurevisor`, then evaluate with this Ruby SDK. The SDK runtime has no Node.js dependency.

Options use kebab case, such as `--project-directory-path`. The camelCase forms from earlier releases still work, and `--root-directory-path` is an alias for `--project-directory-path`. Pass values as `--name=value` or `--name value`. Repeat `--target` to select several targets in order. Run `<command> --help` to list every option.

Duplicate targets are evaluated once, at their first position. `--n` and `-n` accept a positive integer.

### Test

Segment owners and checks run through ordinary SDK gates, including feature and variable dependencies, fixed `at`, context, sticky state and child state. Selected Target segment specializations remain authoritative. Compiled execution definitions restore only missing segments. Attribute only chains may run without an environment. Dependent segments require their selected datafile. Transitive references are preflighted before getters run. Synthetic gates are excluded from coverage. Testing does not automatically run lint.

```bash
bundle exec featurevisor test \
  --project-directory-path=/path/to/featurevisor-project \
  --only-failures
```

See [Testing](https://featurevisor.com/docs/testing/) for authoring specs and [Checks](https://featurevisor.com/docs/testing/#checks) for check syntax and operators.

Useful test options:

- `--key-pattern=<pattern>` and `--assertion-pattern=<pattern>` filter tests.
- `--entity-type=scenario` selects scenarios, and `--entity-type=schema` schema specs, which validate their values with the `featurevisor-schemas` gem as the JavaScript CLI does. Without that gem, each schema spec case fails asking for it. A schema spec's `expectedConstraints` may name `minItems` and `maxItems` of a list field, and `expectedExcluded` lists the paths of the fields the view of the spec's value leaves out, in any order, with `[]` expecting none. `--set=<set>` selects one project set. Omitting `--set` runs all sets.
- `--case=<id>` reruns one expanded case. Copy the opaque ID or rerun command from a failure report.
- `--json --pretty` produces an indented JSON report.
- `--coverage` reports observed rule and override selections. `--uncovered` lists features and global variables without associated specs.
- `--only-failures`, `--quiet`, `--verbose` and `--show-datafile` control diagnostic output.

Printed rerun commands use POSIX shell quoting. JSON reports also include raw argument arrays.

### Test against local monorepo's example-1

Contributor instructions are in the [repository development guide](https://github.com/featurevisor/featurevisor-ruby#development).

### Benchmark

The examples below use a project without environments. Add `--environment=<name>` if your project configures environments. In a sets project, omit `--set` to run every set or pass `--set=<name>`. Repeat `--target=<key>` to evaluate specific target datafiles. The Node.js CLI validates these options and builds the datafiles. Ruby evaluates them. Replace `checkout` with a feature defined in your project.

```bash
bundle exec featurevisor benchmark \
  --project-directory-path=/path/to/featurevisor-project \
  --feature=checkout \
  --context='{"country":"nl"}' \
  --n=1000
```

Use `--variation` for a variation or `--variable=<key>` for a feature variable. Omit `--feature` to benchmark a global variable. Do not combine `--variation` with `--variable`. See [Benchmarking](https://featurevisor.com/docs/cli/#benchmarking).

### Assess distribution

```bash
bundle exec featurevisor assess-distribution \
  --project-directory-path=/path/to/featurevisor-project \
  --feature=checkout \
  --populate-uuid=userId \
  --n=1000
```

Repeat `--populate-uuid=<key>` to generate UUID values for multiple context attributes. Supply one key per option. See [Assess distribution](https://featurevisor.com/docs/cli/#assess-distribution).

## GitHub repositories

- SDK: [featurevisor/featurevisor-ruby](https://github.com/featurevisor/featurevisor-ruby)
- Example application: [featurevisor/featurevisor-example-ruby](https://github.com/featurevisor/featurevisor-example-ruby)

<!-- FEATUREVISOR_DOCS_END -->

<a id="getting-aggregate-evaluations"></a>
<a id="getting-evaluations"></a>

The aggregate evaluation reference has moved to [Evaluate everything at once](#evaluate-everything-at-once).

<a id="sticky-features-and-variables"></a>
<a id="sticky"></a>

The sticky state reference has moved to [Sticky values](#sticky-values).

## Development

### Setting up

After checking out the repository, run `make install` to install dependencies.

### Running tests

```bash
$ bundle exec rspec
$ make test-base
$ make test-example-1
```

Run `bundle exec rspec spec/readme_initialization_spec.rb` to execute the actual initialization snippet with simulated HTTP responses and transport errors. This check also runs in the ordinary SDK suite and CI.

Build and verify both gems with:

```bash
$ make build
```

The build produces `featurevisor-VERSION.gem`, `featurevisor-schemas-VERSION.gem` and `featurevisor-openfeature-VERSION.gem`. The artifact verifier confirms that OpenFeature code and dependencies are absent from the base gem and present only in the provider gem.

### Releasing

The next release is `4.3.0` for all three gems. Keep both Gemfile lockfiles aligned with the shared version. Run `make test`, `make test-base` and `make build` before tagging. The artefact check verifies the provider's exact dependency on the base gem and their separate contents.

- Update the shared version in `lib/featurevisor/version.rb`
- Run `bundle install`
- Push commit to `main` branch
- Wait for CI to complete
- Tag the release with the same version number, for example `vX.Y.Z`
- The workflow verifies that the tag matches the shared version
- The workflow publishes `featurevisor` first, followed by `featurevisor-openfeature`

The gems are separate RubyGems packages built from the same repository. Publishing the base gem first ensures the provider's exact Featurevisor dependency is available when the provider is published. If the second push fails, rerun or retry the provider publication without republishing the existing base version.

### Release notes

Each release's notes are in [RELEASE_NOTES.md](RELEASE_NOTES.md).

## License

MIT © [Fahad Heylaal](https://fahad19.com)
