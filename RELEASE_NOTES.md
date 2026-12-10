# Release notes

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
