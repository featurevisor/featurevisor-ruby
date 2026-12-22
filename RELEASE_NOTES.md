# Release notes

## 4.4.0

- What validating answers with is now the value as the rules read it. A value they read as it is comes back as it was given, a `Struct` included. One they change comes back as the hashes and arrays the gem works with, with string keys, and the value you gave never changes. Rules now read what people enter first, so a field marked `blank: absent` that holds `nil`, `NaN` or only white space counts as missing, text marked `trim: true` loses the white space around it, a field marked `excluded: true` is not there, and so is a field of a variant the value has not chosen. `parse` returns that value too. A result with issues still holds the value you gave.
- Default messages name a field that has a `title` in the form's words, such as `Display name must be at least 2 characters long.`, where they named the path and what was found. A field without a title, and an issue at the schema's root, read as before. A message function that answers no text passes to the next message instead of being used.
- The constraints of an integer follow its exclusive limits and multiples: `exclusiveMinimum: 0` gives a `min` of 1, and `step` is `multipleOf` where there is one. A decimal `number` keeps an exclusive limit as its `min` or `max`, and has no `step`.
- A schema with a rule or a `format` this release does not read, which a newer package wrote, fails the value closed with a `refineError` and one `schema_keyword_unsupported` diagnostic, where those rules were ignored before. `format` reads `date`, `date-time` and `semver` only. Any other shape of text, such as an email address, is a `pattern`.
- An `Integer` beyond a double now fails `type`, as in JavaScript, and large numbers in messages print as a double does. Keys of one hash that read as the same text, such as `:a` and `'a'`, raise `ArgumentError`. A `const` or `enum` value is checked against its `format`.
- `before` and `after` read a date alone, such as `'2026-12-24'`, on either side, as midnight UTC of that day. They did not match one before.

- Schemas read a value once before any rule sees it, so a form's rules, conditions, lookups and checks see the same thing: `excluded`, `blank` and `trim`, and a `oneOf` whose object branches share a field with a `const` in each, which is one object for the value.
- The rules `exclusiveMinimum`, `exclusiveMaximum`, `multipleOf`, `dependentRequired`, and the format `date`, which `render_as` answers as `'date'`. A `required` issue names the key that brought it in `params[:dependentOn]`.
- A limit, a length, a count or a list of choices can be read from an attribute, a global variable, a feature's variable or a table, with `ifMissing` for when there is no value.
- Handles gain `starting_values(saved, context:)`, `from_form_data(data)`, `payload`, `excluded?`, `progress`, `dependents(path)`, `version` and `schema_hash`. `Featurevisor::Schemas.order_issues(issues, handle)` puts issues in the order of the form. `from_form_data` takes a hash of names to arrays of texts, as `CGI.parse` gives, or an array of name and text pairs, as `URI.decode_www_form` gives. It reads the names as posted, so it is not for the nested hashes Rack builds from names with brackets.
- A mutation's path can go on past a `schema` reference, as `properties.guests.items.properties.contact.enum` does, and changes that use of the schema alone.
- The scope a package's evaluation gets has `read(source)`, which answers an attribute, a global variable or a feature's variable as a condition's `valueFrom` does.
- Issues, flattened issues, constraints, choices and progress write JSON as JavaScript's do, through `as_json` and `to_json`, so `render json: result.flatten` sends `formErrors` and `fieldErrors`. Readers stay snake case and `to_h` is as it was.
- `Featurevisor::Schemas.flatten_issues(issues)` flattens any list of issues, and `Featurevisor::Schemas::Issue.of(path, code, message)` builds one of your own, to order with `order_issues` and flatten with the schema's.
- `Featurevisor::Schemas::IssueCode` and `Featurevisor::Schemas::RenderAs` hold the codes and render names as constants. The strings on the wire are the same.
- A handle's `searchable?` is now `can_search?`, as `canSearch` is in JavaScript.
- A key the datafile does not have leaves nothing behind in what a Schemas instance keeps.
- Validation is 15 to 50 percent faster, and views and form data 17 to 30 percent. A package evaluation makes its options and dependency session only when a condition, a read or a module asks, a node with a type is compiled to the validator of that type alone, one place moves through an object's fields and a list's items, what an object requires is worked out once, an enum of plain values is a lookup, text length is counted only when its bytes cannot settle it, a value that is plain already is read as given, and a validation asks once which mutations match a value.
- A form name is read in time that grows with its length, whatever its characters, and stops at more than 256 steps. A path that names a row far past the end of a view's list places nothing and validates on its own. An issue's `params` hold copies of the schema's choices and constant, a result has `as_json`, and an issue's `params` come out with string keys.
- A view labels what it shares before its read starts, so a context set during a read is never taken for older. Diagnostics are reported again for a datafile set with the same revision, and a `oneOf` of references decides whether its branches are constants at each call.
- Schema specs in `featurevisor test` read `stickyFeatures` and `stickyVariables`, and compare `expectedConstraints`.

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
