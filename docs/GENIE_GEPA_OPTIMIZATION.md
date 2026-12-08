# Genie instruction optimization with GEPA

The opt-in `prompt_optimization` bundle job uses MLflow 3.18.0, GEPA 0.1.4 and Databricks Agents 1.13.0 on serverless Databricks compute. It evaluates the actual Genie Agent API, not a separate text-only model. API requests explicitly set `enable_viz: true` (the documented default is false) so native charts are available during evaluation. The calculator math and price-selection rules remain in code. GEPA uses its native StatelessReflectionLM strategy with Databricks SDK-managed authentication, so no external model API key is required.

## Feedback data

The source is the selected Genie's monitoring conversations. The exporter reads all accessible conversations within a pagination bound, includes every positive/negative rated message, and samples six additional unrated messages. It preserves prior user and assistant turns for follow-up requests. Message/conversation identifiers and original rating comments remain linked to each record. Unrated examples stay UNRATED.

Historical responses are imported into MLflow as explicitly marked replay traces, with genuine Genie ratings attached as human feedback. They are not described as internal model spans. Current candidate calls are separately traced by MLflow. Rating comments guide evaluation; historical dollar amounts are not current ground truth.

Datasets are discovered before a versioned training/holdout snapshot is created in the configured UC schema. Entire conversations are assigned to one split, and identical target questions are removed from holdout if already present in training. This prevents direct reuse of the same conversation or question in both splits; it does not guarantee semantic independence of similar workloads. The initial source has only five rated messages, so this is a pilot, not broad statistical validation.

## Optimization

1. Back up source configuration; register baseline instructions as a UC prompt.
2. Create an isolated Genie clone referencing the same calculator functions and tables.
3. Evaluate the baseline on holdout.
4. Run `mlflow.genai.optimize_prompts` using `GepaPromptOptimizer`, a registered feedback judge, and all other scorers already registered in the experiment.
5. Each candidate loads the registry prompt, updates only the sandbox's text instructions, verifies saved configuration, and makes a fresh Agent Mode request with historical context. The responses endpoint accepts exactly one message; prior turns are preserved as explicitly quoted JSON context with a separate current request, not replayed as native conversation state. Calls are serialized to avoid candidate configuration races.
6. Check identical validation/calculation requests and compare displayed monthly scenario amounts with a direct calculator query. Execution or hard-gate failures score zero.
7. Evaluate the selected candidate on holdout; log baseline/candidate metrics, instructions, prompt URI and sandbox ID.

A fixed DCP execution contract is prepended to candidate instructions. Candidates cannot authorize invented math, changed prices, missing scope disclosure, or textual fake charts. The returned native chart flag requires both a visualization tool call and a response visualization artifact, rather than the assistant saying it made a chart.

`max_metric_calls=24` limits optimizer evaluations only. Two transport/verifier smoke calls run before evaluation. Transport failures stop the run; behavioral failures are recorded and scored during optimization. Baseline/candidate holdout calls, judge requests, reflection and dataset imports add work. A two-hour job timeout bounds the run. Do not run two optimizations against the same sandbox; this workflow creates a new sandbox per run.

## Run

The target `space_id` must be set explicitly. The prompt name uses the target catalog/schema. The default reflection/judge model is a Databricks-hosted Claude Sonnet endpoint; change it in job parameters if unavailable.

```bash
databricks bundle deploy -t fevm_validation --profile fevm-naren \
  --var space_id=01f1dec23c071fe68b29cab8c42f3fe8 --auto-approve

databricks bundle run prompt_optimization -t fevm_validation --profile fevm-naren \
  --var space_id=01f1dec23c071fe68b29cab8c42f3fe8 --no-wait
```

The job has no schedule. It never promotes candidate instructions automatically. Before promotion, review holdout metrics and individual traces, verify all supported engines, explicit scenario subsets, defaults, prices and provisional labels, then synchronize approved instructions to `genie/instructions.md`, both JSON configuration copies, and the generated setup notebook. Training-score improvement alone does not establish a better agent. Keep the source backup for rollback. Sandbox agents and UC datasets remain as review artifacts and require lifecycle cleanup when no longer needed.

## STRESS behavior

New first estimates default to LOW, EXPECTED, HIGH and STRESS in the adapter when scenarios are omitted. Explicit JSON subsets are preserved. Genie maps “medium” to EXPECTED. Named presets already default to all calculator scenarios, including STRESS. STRESS is an operating sensitivity, not a forecast, and uses source calculator assumptions rather than a conversational multiplier. Some costs may equal HIGH; this is valid. The chart and table should show all returned scenarios, with one-time costs separate.


## First fevm pilot — December 4, 2026

Job run `329988904745152` and MLflow run `893318639a544b399b7d677d538e1402` completed one mutation cycle (baseline plus one revised prompt), with 24 optimizer metric calls, nine training examples and two held-out examples. Training judge mean rose from 0.5367 to 0.6056; recorded holdout mean fell from 0.49 to 0.10. Candidate prompt version 7 was retained for review and not promoted. The mixed-engine holdout still omitted STRESS, and another response made questionable streaming/proxy assumptions.

Some recorded failures were verifier limitations for correct narrative amounts, rather than money errors. One grouped-label case was independently rechecked against current calculator totals and passes the corrected parser; original pilot scores remain intact. The tiny sample, quoted-history transport, and these parser limitations mean the scores are diagnostic pilot evidence, not a production quality claim. Review individual traces before interpreting score changes. Subsequent source instruction examples and parser changes are separate follow-up fixes; they were not evaluated as part of this completed GEPA candidate.


The focused source example was subsequently deployed and tested separately: a prose five-engine request mentioning LOW/EXPECTED/HIGH returned LOW $89.78, EXPECTED $127.48, HIGH $286.18 and STRESS $480.12, while explicit JSON ["EXPECTED"] returned only EXPECTED $27.00. Both match direct calculator queries. The subset response was reverified in place after adding support for its explicit monthly label; it was not retried to obtain a different answer. Local suite: 83 passing tests. Broader response presentation remains variable, including occasional raw attached tables; these checks establish scenario selection and amount parity, not complete conversational compliance.
