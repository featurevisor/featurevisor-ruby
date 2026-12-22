# Release notes

## 4.4.0

Upgrading:

- Breaking, in the experimental schemas package: its public names are JavaScript's. `Featurevisor::Schemas::ValidationError` is now `Error`, `Constraints` is `FieldConstraints`, `SchemaOption` is `Option`, `Flattened` is `FlattenedIssues`, and `Progress` is public as `Featurevisor::Schemas::Progress`. `flatten` on a result and on an error is now `flattened`, as JavaScript's getter is. `Featurevisor::Schemas.flatten_issues` stays as the one way to flatten a list. The main SDK is not changed.
- A release before 4.4.0 does not read `blank`, so it accepts an empty text for a required field that this one refuses. `engines` on a target does not stop this, so upgrade the applications that validate the same schema together.
- A handle's `searchable?` is now `can_search?`, as `canSearch` is in JavaScript.
- What validating answers with is now the value as the rules read it. A value they read as it is comes back as it was given, a `Struct` included. One they change comes back as the hashes and arrays the gem works with, with string keys, and the value you gave never changes. Rules now read what people enter first, so a field marked `blank: absent` that holds `nil`, `NaN` or only white space counts as missing, text marked `trim: true` loses the white space around it, a field marked `excluded: true` is not there, and so is a field of a variant the value has not chosen. `parse` returns that value too. A result with issues still holds the value you gave.
- A schema with a rule or a `format` this release does not read, which a newer package wrote, fails the value closed with a `refineError` and one `schema_keyword_unsupported` diagnostic, where those rules were ignored before. `format` reads `date`, `date-time` and `semver` only. Any other shape of text, such as an email address, is a `pattern`.
- Default messages name a field that has a `title` in the form's words, such as `Display name must be at least 2 characters long.`, where they named the path and what was found. A field without a title, and an issue at the schema's root, read as before. A message function that answers no text passes to the next message instead of being used.
- The constraints of an integer follow its exclusive limits and multiples: `exclusiveMinimum: 0` gives a `min` of 1, and `step` is `multipleOf` where there is one. A decimal `number` keeps an exclusive limit as its `min` or `max`, and has no `step`.
- An `Integer` beyond a double now fails `type`, as in JavaScript, and large numbers in messages print as a double does. Keys of one hash that read as the same text, such as `:a` and `'a'`, raise `ArgumentError`. A `const` or `enum` value is checked against its `format`.
- `before` and `after` read a date alone, such as `'2026-12-24'`, on either side, as midnight UTC of that day. They did not match one before.
- Schemas read a value once before any rule sees it, so a form's rules, conditions, lookups and checks see the same thing: `excluded`, `blank` and `trim`, and a `oneOf` whose object branches share a field with a `const` in each, which is one object for the value.
- `s.keys` lists schemas in name order by code point.
- A mutation whose operation reaches nothing, such as a `set` under a field that is not there, an `append` to a list that is not there or a `remove` past a list's end, now fails the value closed at the node with `refineError` and one `schema_mutation_error`. A `set` may still add a key to an object or an item at a list's end, and operations apply in order.
- A schema node whose mutations' or issue entries' conditions hold a construct the SDK does not read fails closed with `refineError` and `schema_keyword_unsupported` with `keyword: 'conditions'` and the `construct`. The main SDK's module API gains `find_unsupported_condition(conditions, { readers: readers })`, an addition.
- A view's field runs the `issues` entries of the objects around it that are about the field or inside it, judged on the view's whole input. `with_input` on a field of a view keeps the view's whole input and puts the value at the field, and a field's view with no view around it is judged, never let through as excluded.
- A handle outside a view applies the mutations whose conditions read no input, answered with the instance's context.
- Form data reads a list's rows in index order, numbered from 0, with every row posted kept and no cap on an index, an empty item named by its index as an empty string, an `integer` as a sign and digits and a `number` as a decimal, and leaves out a name with a `__proto__`, `prototype` or `constructor` step. `from_form_data` takes `context:` and reads again under a view of what it read where the schema has mutations.
- Form data reads each row and open value under the mutations its own value brings, a field several variants share by the variant the value chooses, keeps an all empty row of nullable objects, leaves out an optional object nothing was posted for, reads the keys of an object that allows any value as text, and reads only a box as `false`. It stops at the first reading seen before.
- An optional object nobody filled in is not there, and `starting_values` never starts one its parent does not require from defaults alone.
- A required key of an open object is worded by its own key in `messages` and its values by `'*'`, alike in a whole value and a field's handle.
- Every path the package writes quotes a key a path would read otherwise, such as `labels["member.joined"]`, and `field` reads it back, escaped quotes and a `]` inside quotes included. `field` also takes a whole number as a row's index.
- `progress` counts the fields that take a value, an empty list is missing, and a value that is no longer a choice is missing. A list's constraints hold `min_items` and `max_items`, and an item without a title takes its nearest list's.
- Checks fail with `false` or a hash with `params` that join the issue's and fill its message, and checks on one place run in order, lookups first, and stop at the first that fails. A check's issue on a field only a mutation adds has that field's title. What checks and option sources name in `reads` joins `reads` and `dependents`.
- A lookup whose key field has no value waits silently, unless `ifMissing` gives a `value`.
- Checks and lookups run only for a field the value's rules have now, a check's params that are not JSON values fail it closed with `schema_check_error`, a field a check reads across rows lists the other rows among its dependents, `dependents` gives the same frozen list while it says the same, and an error raised while an issue is worded reaches the caller.
- `readOnly` on an object reaches its fields, a saved optional object that holds no value starts as nothing saved, an open object's value issue carries its `key`, a missing discriminator names only a mutation that changes which branches there are, and `progress` counts a choice a lookup took away as missing.
- `version` follows a datafile that keeps its revision, and `subscribe` follows `version`, so a context or a sticky value its rules read is heard too.
- `version` is the schema's hash and a digest of what its rules read in the handle's context, never the context in clear. An `enum` issue of a list of consts names the mutation that changed one of its branches.
- A field's handle runs a check that reads only inside the field, `dependents` of a path also lists what reads around it and inside it, and the fields of an object its parent always requires no longer list each other.
- The main SDK's module API names the first unknown key of a condition construct in order of code points, so the words of `comparison` and `valueFrom` diagnostics list keys sorted.
- A field path of more than 256 steps, longer than any form holds, is validated alone and has no `dependents`.

New:

- The rules `exclusiveMinimum`, `exclusiveMaximum`, `multipleOf`, `dependentRequired`, and the format `date`, which `render_as` answers as `'date'`. A `required` issue names the key that brought it in `params[:dependentOn]`.
- A limit, a length, a count or a list of choices can be read from an attribute, a global variable, a feature's variable or a table, with `ifMissing` for when there is no value.
- A mutation's path can go on past a `schema` reference, as `properties.guests.items.properties.contact.enum` does, and changes that use of the schema alone.
- Handles gain `starting_values(saved, context:)`, `from_form_data(data)`, `payload`, `excluded?`, `progress`, `dependents(path)`, `version` and `schema_hash`. `Featurevisor::Schemas.order_issues(issues, handle)` puts issues in the order of the form. `from_form_data` takes a hash of names to arrays of texts, as `CGI.parse` gives, or an array of name and text pairs, as `URI.decode_www_form` gives. It reads the names as posted, so it is not for the nested hashes Rack builds from names with brackets.
- The scope a package's evaluation gets has `read(source)`, which answers an attribute, a global variable or a feature's variable as a condition's `valueFrom` does.
- Issues, flattened issues, constraints, choices and progress write JSON as JavaScript's do, through `as_json` and `to_json`, so `render json: result.flattened` sends `formErrors` and `fieldErrors`. Readers stay snake case and `to_h` is as it was.
- `Featurevisor::Schemas.flatten_issues(issues)` flattens any list of issues, and `Featurevisor::Schemas::Issue.of(path, code, message)` builds one of your own, to order with `order_issues` and flatten with the schema's.
- `Featurevisor::Schemas::IssueCode` and `Featurevisor::Schemas::RenderAs` hold the codes and render names as constants. The strings on the wire are the same.
- A handle's `messages:` takes the shape of a schema's messages: a key that holds a message is an issue code and a key that holds a map is a field path, so `'address.city' => { ... }` and `address: { city: { ... } }` word the same field, and an item is `[]` at any index.
- `from_form_data` also reads a raw `application/x-www-form-urlencoded` body as a string, in the order posted, decoded as a browser's `URLSearchParams` does. Any other input raises `ArgumentError`.
- Schema specs in `featurevisor test` read `stickyFeatures` and `stickyVariables`, and compare `expectedConstraints`.
- Schema specs in `featurevisor test` also read `expectedExcluded`, and `expectedConstraints` may name `minItems` and `maxItems`.
- `featurevisor test` fails every case of a spec lint refuses, listed with `_test.refusal`, with one error per refusal worded with the spec's source and the path in it, builds nothing for it, runs the other specs and fails the run. It reaches the fields of `expectedConstraints` and `expectedExcluded` without joining keys by dots.
- `featurevisor test` fails an `expectedConstraints` path that names no field, and walks the rows of a schema that is itself a list for `expectedExcluded`.
- The module API has `get_generation`, which counts what evaluations read and grows with every new datafile, context, sticky value and module, before any listener hears of the change.

Fixed:

- A request cannot decide how long a validation takes. Checks in code beside many rows, a recursive `oneOf`, many combinations of mutations, many excluded or listed fields, long field paths, posted numbers of a million digits and the dependents of a large group no longer cost far more than their size, and what a schema keeps per combination is bounded.
- A module or event listener added before the schemas instance gets answers under the change of context, sticky values or datafile it hears of, where it could get the ones from before.
- A deep value in a fiber answers as it does on a thread, where it raised `SystemStackError`. In a fiber, a value or a path nested more than 32 deep is read on a new thread, which is given the fiber locals, the thread variables and the Rails execution state of the caller. A value nested deeper than a thread holds fails closed with `refineError`.
- A key the datafile does not have leaves nothing behind in what a Schemas instance keeps.
- A view labels what it shares before its read starts, so a context set during a read is never taken for older. Diagnostics are reported again for a datafile set with the same revision, and a `oneOf` of references decides whether its branches are constants at each call.
- A form name is read in time that grows with its length, whatever its characters, and stops at more than 256 steps. A path that names a row far past the end of a view's list places nothing and validates on its own. An issue's `params` hold copies of the schema's choices and constant and come out with string keys.
- `from_form_data` reads choices written as constants, such as `oneOf: [{const: 1}, {const: 2}]`, as the numbers or booleans they are, nullable or not, and a list that can be `null` by its name given several times. Both were read as text before, which the field's rules refused.
- Validation is 15 to 50 percent faster, and views and form data 17 to 30 percent. A package evaluation makes its options and dependency session only when a condition, a read or a module asks, a node with a type is compiled to the validator of that type alone, one place moves through an object's fields and a list's items, what an object requires is worked out once, an enum of plain values is a lookup, text length is counted only when its bytes cannot settle it, a value that is plain already is read as given, and a validation asks once which mutations match a value.

## 4.3.0

- Every evaluation a module, an observer or a detailed getter's caller gets has a `:key`, and a package's evaluation has its own `:type`, `:key`, `:reason` and `:details`.
- A module can have `observe_evaluation`, which sees every evaluation the caller gets, errors included, with where it came from and its context. One that raises is reported as `module_observer_error`.
- `after_evaluation` runs for a package's evaluations too, such as a schema validation, so a module that changes every evaluation without checking `:type` changes those too. It no longer gets an evaluation that failed while evaluating, such as when a `bucket_key` hook raised, and one that returns no evaluation fails the evaluation.
- The module API's `evaluate` now answers through every phase. What it did before is `read`, so a package built on the earlier `evaluate` answers `error` until it moves to `read`. The schemas gem moves with the SDK, so update both together.
- When a module's `before_evaluation` raises, none of the phase's changes apply, and the failed evaluation is named as asked. A failed evaluation is otherwise named as a successful one would be, after the feature a module redirected to.
- A dependency read twice in one evaluation is evaluated, and so seen by modules, once, whatever numbers, times, dates, symbols or objects the context holds, for a context of up to 10,000 values. The memo no longer serializes the context twice on every dependency read, so a read with a small context is about 40 percent faster, and one with 4,000 values in its context 4 to 26 times faster, depending on what they are.
- `before_evaluation` that returns no options, `nil` or anything but a hash, fails the evaluation, before the next module runs. One that builds its own options keeps the instance's datafile, diagnostics and modules, where a getter failed before.
- A `ScriptError`, such as `NotImplementedError`, or a `SystemStackError` from a module fails the evaluation, as a `StandardError` does, where it escaped the getter before.
- A variation or a feature's variable whose flag failed while evaluating reports one `evaluation_error`, not two.
- A schema validation whose condition fails, such as one reading a dependency cycle, fails the value closed with a `refineError`, where that condition only failed itself before.
- A package evaluation's `evaluation_error`, and one from `match_conditions`, are reported from the instance, with no module name, to every diagnostic handler, the module that asked's own included. They were reported as that module's own, and skipped its handlers.
- Merging into the context or the sticky values, and adding or removing modules, from several threads at once loses no update.
- A failed variation or variable returns the call's default whatever failed, a module's `before_evaluation` or `after_evaluation`, the evaluation or its dependencies, a global variable's included, and the detailed evaluation carries it with reason `error`. Before, only a failure while evaluating returned the default, and the others returned `nil`.

## 4.2.0

- Conditions written for a newer release than the SDK, such as an operator or a `valueFrom` source it does not know, fail closed and report [`condition_unsupported`](README.md#evaluation-errors), in definitions and in a package's conditions alike.
- A comparison can read its other side through `valueFrom`, from the context, a global variable or a feature's variable, and in a package's conditions from its readers.
- `Featurevisor::Conditions.condition_is_matched` reads a condition hash with symbol keys when it has the symbol key `:attribute`, and with text keys otherwise. A hash mixing both, which matched before, no longer does. Datafiles are read with symbol keys throughout, so only hashes built by hand are affected.
- A variable comparison whose path holds a negative number, a fraction or a part that is neither a number nor text does not match, so the next rule is tried, and `not` around it matches. Before, it failed the evaluation with reason `error`.
- Diagnostics from evaluations carry `:originalError` only when there is an error, as the JavaScript SDK's do. Before, some carried `originalError: nil`.
