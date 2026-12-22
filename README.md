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

Schemas are experimental, so their API may change in a minor release, as in JavaScript.

### Create a schemas instance

They are a separate gem, released with the same version as the SDK:

```ruby
gem 'featurevisor-schemas', '~> 4.3'
```

Create it from the SDK instance. Call it `s`, as the SDK instance is `f`:

```ruby
require 'featurevisor-schemas'

s = Featurevisor::Schemas.create(f)
```

It holds no copy of the schemas. Every call reads the datafile `f` has now, so a [new datafile](#update-the-datafile) applies at the next validation. Compiled schemas are kept until a datafile changes them, and handles are safe to share between threads on MRI, whose execution model the SDK's warm reads rely on too. Reads of what is kept take no lock, so another Ruby implementation is not guaranteed.

### Validate a value

```ruby
value = {
  email: 'user-1@example.com',
  displayName: 'A',
  country: 'nl'
}

result = s.validate('signUp', value)

unless result.valid?
  # show result.issues beside the form's fields
end
```

- `s.validate(key, value)` returns a result with its `issues` and its `value`. It never coerces, fills defaults or strips keys the schema allows.
- The rules [read what people enter](https://featurevisor.com/docs/schemas/#read-what-people-enter) first, so an empty field counts as missing. `value` is the value as they read it, without what the schema [leaves out](https://featurevisor.com/docs/schemas/#send-what-was-checked) and with text trimmed. A value they read as it is comes back as it was given, a `Struct` included. One they change comes back as the hashes and arrays the gem works with, with string keys, and the value you gave never changes. A result with issues holds the value you gave.
- `s.valid?(key, value)` returns a boolean.
- `s.parse(key, value)` returns that same `value`, or raises `Featurevisor::Schemas::ValidationError`, for a controller or a script that wants a value or a stop.
- All three take `context:`, merged over the instance's, for the [conditions](https://featurevisor.com/docs/schemas/#read-the-context) a schema's rules read.
- A validation runs as the schema's own evaluation, through every [module](#modules) phase, with `type` `schema` and the schema's `key`, so context a module adds reaches every condition, as it does for flags. Its `:reason` is `valid`, `invalid` or `schema_not_found`, and its `:details` hold `valid`, the schema's `hash` and each issue by `path`, `code` and `mutation`, never a value or a message, all frozen. The result follows what `after_evaluation` returns: `valid` passes the value, and `error`, or `invalid` with no issues, fails it closed with one `refineError`, worded like any other issue. A condition that fails, such as one reading a dependency cycle, fails the value closed too.
- `s.keys` lists the schemas the datafile has, and `s.key?(key)` says whether it has one.

A value can be hashes with string or symbol keys, arrays and primitives, or a `Struct`. A number that is `NaN` reads as an empty one.

- Every number is read as a double, as in JavaScript. An `Integer` too large for one is not finite, so it fails `type`, and two integers a double cannot tell apart are the same, so `9007199254740992` and `9007199254740993` repeat. A `BigDecimal` or a `Rational` is not a number here and fails `type`, so pass a `Float`.
- A symbol key is read as its text. A hash holding both `:name` and `'name'` raises `ArgumentError` rather than let one hide the other.
- Text in another encoding is converted to UTF-8. An invalid byte counts as one character, matches no `pattern`, and never raises. A key no schema can hold is a key the schema does not have.
- Names are read as posted, but a name of more than 256 steps is left out of form data.

A key the datafile does not have fails closed, with one `schemaNotFound` issue, and a `schema_not_found` [diagnostic](#diagnostics) at `warn`, once per key and datafile. A field the schema lacks reports its `schemaNotFound` issue alone, since the schema is there. `s.get` keeps no handle for a key the datafile lacks.

### Read the issues

Every issue has a `message`, a `path` of object keys and array indices, the `code` of the rule that failed, its `params`, and the `schema` validated. `issue.field` gives its path as a form names a field, such as `items.0.name`.

Validation reports every issue it finds, so a form can mark every field at once. An issue about a field with a [title](https://featurevisor.com/docs/schemas/#title-the-fields) carries it in `params[:title]`, and one whose rule a [mutation](https://featurevisor.com/docs/schemas/#mutations) set names it in `mutation`.

| Code                                   | Raised when                                                               |
| -------------------------------------- | ------------------------------------------------------------------------- |
| `type`                                 | The value has another type                                                |
| `const`, `enum`                        | The value is not one allowed                                              |
| `minimum`, `maximum`                   | A number is out of range                                                  |
| `exclusiveMinimum`, `exclusiveMaximum` | A number is at or past a limit it must stay within                        |
| `multipleOf`                           | A number is not a whole multiple                                          |
| `minLength`, `maxLength`               | A string is too short or too long                                         |
| `pattern`, `format`                    | A string has the wrong shape, or is not a `date`, `date-time` or `semver` |
| `minItems`, `maxItems`                 | An array has too few or too many items                                    |
| `uniqueItems`                          | An array repeats an item                                                  |
| `required`, `additionalProperties`     | A key is missing, or there is one it does not allow                       |
| `oneOf`                                | No branch matches, or more than one does                                  |
| `refine`                               | An `issues` entry matches, or a [check in code](#check-in-code) fails     |
| `refineError`                          | A check in code raises, or the schema itself cannot be applied            |
| `schemaNotFound`                       | The datafile has no such schema or field                                  |

A `required` issue's `params` hold `key`, and `dependentOn` when the key is [brought by another](https://featurevisor.com/docs/schemas/#require-keys-together). Where several keys bring it, the first by name, in order of code points, is named.

Validation promises no order. `Featurevisor::Schemas.order_issues` puts issues in the order of the form, by a handle's fields in their [order](#read-annotations), for a summary at the top or for focusing the first field with one:

```ruby
ordered = Featurevisor::Schemas.order_issues(result.issues, s.get('signUp'))

ordered.first.field
```

It returns a new list, and issues at one place keep the order they came in. Give it the handle `with_input` makes for the value when mutations or a choice bring some of the fields. It takes any objects that have a `path`, so a server's own findings can be placed with the rest.

A `result` is not JSON itself. Its `value` is yours, so send `result.flatten` or `result.issues`, though `as_json` on a result gives JavaScript's `{ "value" }` or `{ "issues" }`, and an issue's `params` come out with string keys. An issue's `params` hold copies of the schema's own choices and constant, so changing them changes nothing in its rules.

`result.flatten` groups the messages by field, in the shape of Zod's `flattenError`, and so does `flatten` on a `ValidationError`, for an error response. Issues, flattened issues, constraints, choices and progress write JSON as JavaScript's do, with `as_json` and `to_json`, so `render json: result.flatten` sends `formErrors` and `fieldErrors`, and an issue sends `message`, `path`, `code`, `params`, `schema` and `mutation` when it has one. Readers stay snake case, and `to_h` is as it was.

A server often has issues of its own, such as an email a unique index refuses. Build one with `Featurevisor::Schemas::Issue.of(path, code, message)`, where the path is a list or text such as `address.city`, then merge, order and flatten the lot:

```ruby
taken = Featurevisor::Schemas::Issue.of(['email'], Featurevisor::Schemas::IssueCode::REFINE, 'That email is registered')

issues = Featurevisor::Schemas.order_issues(result.issues + [taken], s.get('signUp'))

render json: Featurevisor::Schemas.flatten_issues(issues), status: :unprocessable_entity
```

`Featurevisor::Schemas::IssueCode` holds a constant for each code, such as `IssueCode::REQUIRED`, and `Featurevisor::Schemas::RenderAs` one for each answer of `render_as`, such as `RenderAs::SELECT`. They are the same strings the issues and handles carry, and each module lists them in `ALL`.

### Get a handle

A handle is one schema as an object your code holds: it validates, and describes the schema's fields, constraints, choices and annotations for a form. `s.get(key)` gives one:

```ruby
sign_up = s.get('signUp')
```

A handle is stable, and reads the current datafile whenever it is used, so keep one for the life of the application.

The examples below use one schema, `signUp`, which a project writes once in `schemas/signUp.yml`. A business account must give a tax ID, and a personal one need not:

```yml {% path="schemas/signUp.yml" %}
type: object

required:
  - email
  - displayName
  - accountType

properties:
  email:
    type: string
  displayName:
    type: string
    minLength: 2
  accountType:
    type: string
    enum: [personal, business]
  taxId:
    type: string

mutations:
  - key: business
    conditions:
      - input: accountType
        operator: equals
        value: business
    mutate:
      required:appendUnique: taxId
```

| Member                                      | What it is                                                                                                                 |
| ------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------- |
| `validate`, `valid?`, `parse`               | As on `s`, without the key                                                                                                 |
| `field(path)`                               | The handle of one field, such as `field('displayName')`                                                                    |
| `fields`                                    | An object's fields' handles, in [order](#read-annotations), each with its `name`                                           |
| `constraints`, `field_constraints`          | HTML validation attributes, and `field_constraints` by field path on an object, [below](#read-constraints-and-choices)     |
| `options`, `field_options`, `option(value)` | Its choices, `field_options` by field path on an object, and one choice by value                                           |
| `render_as`                                 | What its rules say the field renders as, such as `'select'`                                                                |
| `annotations`                               | Its [annotations](#read-annotations)                                                                                       |
| `starting_values(saved)`                    | The values [a form starts with](#start-a-form)                                                                             |
| `from_form_data(data)`                      | A value read from [form data](#read-form-data)                                                                             |
| `with_input(input)`                         | The same handle with an [input](#follow-the-values-typed-so-far)                                                           |
| `excluded?`                                 | Whether the field [does not apply](#leave-out-what-does-not-apply) now                                                     |
| `payload`                                   | With an input, that input [as the rules read it](#leave-out-what-does-not-apply)                                           |
| `progress`                                  | The fields required now, and those [without a value](#show-what-is-left)                                                   |
| `reads`                                     | The fields its rules' conditions read                                                                                      |
| `dependents(path)`                          | The fields to [validate again](#validate-again-at-the-right-time) when one changes                                         |
| `version`, `schema_hash`                    | Text that changes when the same value could [validate otherwise](#validate-again-at-the-right-time), and the schema's hash |
| `subscribe { }`                             | A call when a [new datafile](#listen-for-changes) changes the schema                                                       |
| `key`, `path`, `name`                       | The schema's key, and the field's path and own name                                                                        |

`field` takes a field name as form libraries write it: `address.city`, `items.0.name` or `items[0].name`, and `items[].name` for every item alike. It follows references, and goes into a nullable object and the [branches one field tells apart](https://featurevisor.com/docs/schemas/#tell-objects-apart). It stops at any other `oneOf`. A path the schema lacks fails closed with `schemaNotFound`.

### Read constraints and choices

`constraints` are named after HTML attributes:

```ruby
sign_up.field('displayName').constraints
# required: true, min_length: 2, max_length: 40

sign_up.field('displayName').constraints.attributes
# { required: true, minlength: 2, maxlength: 40 }, for a view
```

- `required`, when the key is required, so an input left empty fails. A key `required` lists counts, whether or not `properties` holds it, so an object with `additionalProperties` only, or none at all, still reports each missing key as `required`
- `min_length` and `max_length`, from the same rules on a string
- `min` and `max`, from a number's limits, so an `integer` with `exclusiveMinimum: 0` has `min` of 1
- `step`, for an `integer`: its `multipleOf`, or 1. A `number` has none, and a number input without one takes whole steps, so write `step="any"` before the attributes
- `multiple`, for an array, such as a multiple select

`options` lists a field's choices in the order of its rules, each with what its [annotations](https://featurevisor.com/docs/schemas/#label-the-choices) say, and `option(value)` finds one, for showing a value saved earlier:

```ruby
country = sign_up.field('country')

country.options              # nl, de and be, each with its fields
country.option('nl').title   # 'Netherlands'
country.option('fr')         # nil
```

A schema the datafile lacks has no constraints and no choices, so a form renders before its datafile arrives. `render_as` answers the switch every generic form writes, from the field's rules alone: `'text'`, `'date'`, `'date-time'`, `'version'`, `'number'`, `'boolean'`, `'select'`, `'multiselect'`, `'object'` or `'list'`. Your own annotation, such as `input: select`, still wins over it.

### Read annotations

A handle's `annotations` are its node's own, and `fields` gives an object's fields in its `order`:

```ruby
sign_up.annotations['title'] # 'Create your account'

sign_up.fields.map(&:path)
# ['displayName', 'email', 'country']
```

`default` is the value a form starts a field with, and a handle from `with_input` has the one a [mutation sets](https://featurevisor.com/docs/schemas/#start-a-field-with-a-value). Fields an `order` annotation leaves out come after it, in name order by Unicode code point, as in every SDK. A field or schema the datafile lacks has no annotations, `{}`. [Annotations](https://featurevisor.com/docs/schemas/#annotations) on Schemas writes them.

### Start a form

`starting_values` gives the values a form starts with, each field's [`default`](https://featurevisor.com/docs/schemas/#start-a-field-with-a-value), and `starting_values(saved)` puts a saved record's own values over them:

```ruby
sign_up.starting_values
# { 'country' => 'nl' }

sign_up.starting_values({ 'id' => 7, 'displayName' => 'Ada', 'accountType' => nil })
# { 'country' => 'nl', 'displayName' => 'Ada' }
```

- A key the schema does not have is left out, such as the record's `id`, since it would fail the whole form.
- A field saved as `nil` starts empty, never from its default, so nobody's cleared answer comes back. A record saved as `nil` is no record, and starts from the defaults.
- A default follows the [mutations](https://featurevisor.com/docs/schemas/#mutations) that match, in the context and for the values the form starts with. Pass `context:` for another context.
- `sign_up.field('invites[]').starting_values` is what a new row of a list starts with.

It checks nothing and changes nothing you give it. What it returns has string keys and shares nothing with the datafile. Before the datafile has arrived it gives `{}`.

### Follow the values typed so far

A handle's constraints and choices describe the schema's own rules, which no condition changes. `with_input(input)` gives the same handle with an input, such as a form's values, with the [mutations](https://featurevisor.com/docs/schemas/#mutations) that match it applied, so a tax ID shows as required once a business account is chosen:

```ruby
values = {
  accountType: 'business',
  country: 'nl'
}

sign_up.field('taxId').constraints.required                    # false
sign_up.with_input(values).field('taxId').constraints.required # true
```

Every member follows the input, at every depth. Make one where you render rather than keeping one, since it answers for the input as it is now. `reads` lists the fields the conditions of a handle's mutations and issues read, so a form can validate again only when one of them changes.

### Leave out what does not apply

A field the schema [excludes](https://featurevisor.com/docs/schemas/#leave-out-what-does-not-apply) stays in `fields`, so your form chooses whether to hide it or keep its place. `excluded?` says which, and `payload` is the input as the rules read it. Once `signUp` leaves the tax ID out of a personal account:

```ruby
view = sign_up.with_input({
  email: 'user-1@example.com',
  displayName: ' Ada ',
  accountType: 'personal',
  taxId: 'NL123456789'
})

view.fields.reject(&:excluded?).map(&:name)
# every field but taxId

view.payload
# { 'email' => 'user-1@example.com', 'displayName' => 'Ada', 'accountType' => 'personal' }
```

`payload` also leaves out what is empty and trims what the schema trims, and the fields of a variant the input has not chosen. It validates nothing, so it suits a draft. It is `nil` outside a view.

To send or store a value, use what `validate` or `parse` returns, which leaves out the same and passed every rule. Nothing checks an excluded field, and a request can hold anything in one, so never store the body itself.

### Show what is left

`progress` lists every field required now, and those of them without a value, for "2 of 6 filled" or a list of what is missing. It follows the values, inside the objects and rows they hold, and validates nothing:

```ruby
progress = sign_up.with_input({
  accountType: 'business',
  displayName: 'Ada'
}).progress

progress.required # ['email', 'displayName', 'country', 'accountType', 'taxId']
progress.missing  # ['email', 'country', 'taxId']
```

Within an object, the fields come in the order `required` lists them, then those `dependentRequired` brings, then what the fields hold, by field name in order of code points, and rows by index.

### Validate again at the right time

One field's change can make another wrong. `dependents` gives the fields whose rules read a field, whether or not they match now, so a form validates those again and no others:

```ruby
sign_up.dependents('accountType') # ['taxId']
```

The rules can change while a form is open too. `version` changes when the same value could validate otherwise: with a datafile that changes the schema, and with the context or the sticky values its rules read, such as a limit your application fetched late. `schema_hash` is the hash the build wrote for the schema, or `nil` for one the datafile lacks. It is not named `hash`, since every Ruby object has a `hash` that must be a number. Validate again when the version changes:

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

`messages:` on `s.get` words one form, by field and code, such as `{ displayName: { maxLength: 'Names fit {maxLength} characters' } }`. For each issue, the first of these that words it wins:

1. A check in code's own message, then the form's.
2. The schema's own, and then the `message` of its [issues](https://featurevisor.com/docs/schemas/#issues) entry.
3. The application's, from `messages:` on `create`.
4. The default, in English.

`translate:` on `create` gets each issue, with the message chosen, and returns what the issue says, or `nil` to keep it. With translations, `messages:` holds keys, such as `errors.required`, and `translate:` turns each into text:

```ruby
s = Featurevisor::Schemas.create(
  f,
  translate: ->(issue, info) { I18n.t(issue.message, **issue.params, default: nil) }
)
```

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

- `check` gets the value at its path, and `info` with the whole `input` and the `context`, where `info.read('country')` reads another field. It returns `true` when the value passes.
- It runs after the schema's rules, and only when nothing at or inside its path has an issue already, so a name that is too short never reaches your database.
- Without a `path`, the check gets the whole value, and runs only when the value has no issue at all. `reads` names other fields whose issues hold it back too, such as `items` for a check of an order's total.
- Its issue has code `refine` and `params[:refine]` `'nameAvailable'`, with the field's title. A check that raises gives `refineError`, and validation fails closed.
- Checks run in order, synchronously.

A check runs once for every row or value its path reaches, one after another, so a list of 1,000 rows calls it 1,000 times. A check that calls a service can keep its answers by value.

### Options from your application

Some lists only your application can answer for, such as cities for a `city` field. Give a handle an `OptionSource` in `option_sources:`, with a `key`, a `path`, and a `search`, a `lookup` or both:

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

city.search('am')
# Amsterdam and Amersfoort
```

- `search` returns choices shaped like `options`, or values alone. A handle's `search` passes it the values given to `with_input`, so the cities follow the country. `can_search?` says whether a field has one.
- `lookup` returns the choice for a value, `true` when it carries nothing more, or `nil` when there is none. A handle's `lookup(value)` returns the schema's own choice first, then the source's.
- Validation runs `lookup` as a [check in code](#check-in-code), after the schema's rules, only for a value that is there, and not while a field `reads` names has an issue. A value it cannot find has code `enum`, worded by `message`.

### Read form data

A form posted to a server arrives as text. Validation never coerces, so read it by the schema's types first. `from_form_data` takes a hash of names to arrays of texts, as `CGI.parse` gives, or an array of name and text pairs, as `URI.decode_www_form` gives, which keeps the order a browser posted them in:

```ruby
pairs = URI.decode_www_form(request.raw_post)

value = sign_up.from_form_data(pairs)
result = sign_up.validate(value)
```

| Form data                                      | Value                                    |
| ---------------------------------------------- | ---------------------------------------- |
| Names such as `address.city` or `items.0.name` | Nested hashes and arrays                 |
| A name given several times, or `tags[]`        | An array, for an array field             |
| An empty string                                | Missing, or `nil` for a nullable field   |
| An `integer` or `number` field                 | The number its text spells, or the text  |
| A number too large to hold, such as an ID      | The text, which the field's type refuses |
| `on` or `true` in a `boolean` field            | `true`                                   |
| `false`, or a box left unchecked               | `false`, as a checkbox sends nothing     |
| A name the schema does not describe            | Left out, such as a submit button's      |
| A required list with nothing chosen            | `[]`, as a multiple select sends nothing |
| A row of objects with every input empty        | `{}`, so later rows keep their indices   |
| An index not below the number of entries       | Left out                                 |

```ruby
sign_up.from_form_data(URI.decode_www_form(
  'email=user-1%40example.com&accountType=business&seats=10&newsletter=on&invites.0.name=Grace&invites.1.name=&submit=Sign+up'
))
# {
#   'email' => 'user-1@example.com', 'accountType' => 'business', 'seats' => 10, 'newsletter' => true,
#   'invites' => [{ 'name' => 'Grace' }, {}]
# }
```

Unchecked boxes and empty required lists read this way at every depth, even inside an object no input names. An optional object no input names is filled in only when that is all it requires, so an optional address that needs a city stays absent rather than failing. Text a field cannot take, such as `yes` for a boolean, stays text, and validation reports its `type`. An index must be below the number of entries the form data holds, so one field cannot build a list of thousands.

Rack and Rails parse names with brackets, such as `items[][name]`, into nested hashes before your code sees them. That is no input for `from_form_data`, which reads the names as posted. Read the posted text, as `request.raw_post` above, or pass a controller's `params` straight to `validate` when its keys are already the schema's.

### Validate on the server

`parse` answers a request with the value as the rules read it, or a `ValidationError`, whose `flatten` gives the issues by field:

```ruby
class SignUpsController < ApplicationController
  def create
    value = Featurevisor.schemas.parse('signUp', params.to_unsafe_h)
    render json: create_account(value)
  rescue Featurevisor::Schemas::ValidationError => error
    render json: error.flatten, status: :bad_request
  end
end
```

`Featurevisor.schemas` stands for wherever your application keeps `s`. A rule changed in your project reaches the browser and the server at their next datafile, so the two never disagree.

### Listen for changes

`subscribe` calls its block when a new datafile changes the schema, through a schema it references too, and returns a lambda that stops it:

```ruby
stop = s.get('signUp').field('country').subscribe { render_choices }
```

A datafile whose schema is unchanged calls nothing. `s.close` stops every listener the instance started and removes its module from the Featurevisor instance.

### Patterns

Schema patterns are JavaScript regular expressions with the `u` flag, and they mean the same here: `^` and `$` are the start and end of the value, `\s` is JavaScript's whitespace, and `.` reads an emoji as one character, as lengths do. Trimming and blank text use the same white space `\s` matches, which `String#strip` does not: it leaves out U+00A0 and U+FEFF and takes a null character. A pattern that does not compile with `u`, such as `[a-z\_]`, fails every value, as does a `type` the package does not know, which reports a `type` issue.

### Failing closed

A schema that fails values closed says why with an `error` [diagnostic](#diagnostics), once per datafile revision, so a new datafile reports again:

- `schema_pattern_unsupported`, for a pattern that does not compile.
- `schema_mutation_error`, with `refineError`, for a mutation whose operations cannot be applied.
- `schema_reference_depth`, with `refineError`. Validation follows at most 128 references inside one another, which limits how deep a value can nest through them: a tree whose nodes each reference the tree's schema can be 128 levels deep, and the node at the 129th fails closed. The message reads `Schema "tree" fails the value closed, since its references nest more than 128 deep in the value, or come back to it at the same value.`
- `schema_keyword_unsupported`, with `refineError`, for a rule or a `format` this release does not read, which a newer package wrote into the schema. Upgrade the gem, or keep it out of what the target delivers.
- `schema_read_missing` and `schema_read_invalid`, with `refineError`, for a limit [read from elsewhere](https://featurevisor.com/docs/schemas/mutations/#read-limits-from-elsewhere) that has no value, or one it cannot use, such as text for a `maximum`. `ifMissing` says what to do instead.
- `schema_read_skipped`, at `debug` and every time, when `ifMissing: skip` let a value pass without its limit.
- `schema_check_error`, with `refineError`, for a [check in code](#check-in-code) or an option source's `lookup` that raises. Its `details` hold `schemaKey`, `check`, the check's key, and `path`, the check's path as written or an empty string, and the diagnostic carries the `originalError`. It is reported once per schema and check.

### Fields validated alone

A field's handle validates the field's value, so a check's `info.input` in a handle from `field` is the field's value, and only checks that read no other field run there. A handle from the schema's root with `with_input`, such as `with_input(values).field('city')`, gives the whole input. Ruby has no way to give a field handle no value, since `nil` is JSON null, which is a value, so a field validated with `nil` is checked as null and not read as absent.

The message translator, `translate:`, runs last, once mutations have named the issues whose rules they set or changed, so it sees `issue.mutation`.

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
- `--entity-type=scenario` selects scenarios, and `--entity-type=schema` schema specs, which validate their values with the `featurevisor-schemas` gem as the JavaScript CLI does. Without that gem, each schema spec case fails asking for it. `--set=<set>` selects one project set. Omitting `--set` runs all sets.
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
