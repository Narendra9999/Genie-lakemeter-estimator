# DCP Genie instruction review

Reference: [Databricks Genie best practices](https://docs.databricks.com/aws/en/genie-agents/best-practices), reviewed 2026-12-04.

## Changes

The global policy decreased from 19,458 to 4,630 characters (76.2%). It retains routing, first-estimate behavior, trust boundaries, presentation and specific clarification triggers. Detailed field mappings and model-row translation belong to the `dcp_check_inputs` function contract. The model allocation, token/corpus baselines and calculator defaults are read from code, rather than restated in the global prompt. The retained global text covers conversational preparation, validation order, scenario selection and pricing disclosures; the financial-agent example is a structural reference, not a sufficient policy for a calculator with incomplete inputs.

`calculator/dcp_adapter.py` previously emitted obsolete recovery guidance recommending `dcp_request` and inconsistent override handling. Recovery now preserves facts, merges answers into the request, and directs validation followed by calculation on identical JSON. Calculator formulas are unchanged.

A live diagnostic found another conflict: `dcp_intake_questions` labeled runtime as REQUIRED with no default, although the adapter applies a planning baseline. The intake generator now exposes the same numeric baselines as DEFAULT, and the engine-input generator removes contradictory pending/confirmation wording for those defaultable fields. Explicit null remains unknown; workload/model choices remain required.

## Applicable guide recommendations

| Recommendation | DCP implementation / assessment |
| --- | --- |
| Focused purpose and sources | DCP only, five engines; four attached tables. Six request sections reflect recurring and one-time Model API, not six engines. |
| Prefer structured logic | Source calculator owns formulas; adapter owns defaults, identities, scope validation, confidence and RAG expansion; rate provider owns fallback selection. No prompt-based rate calculation. |
| Concise global context | Purpose, request preparation, summaries, and explicit clarification rules replace repeated implementation details. |
| Trigger + missing detail + action + example | Final clarification section asks a concrete discovery question when workload is unknown; identifies genuine conflicts; limits refinement to three relevant questions. |
| Customize summaries in text | Dedicated summary heading retains cost-first output, confidence, pending scope, fallback disclosure, and native-chart behavior. These remain language-model responsibilities. |
| Metadata and synonyms | Existing input-requirements columns have descriptions/synonyms; eligible categorical columns use matching. Field schemas remain in the requirements table and function contracts. |
| Focused examples | Existing examples cover workload routing, validation, totals, line items, rates and scenario requests. They are retained rather than replacing domain coverage with a single prompt example. |
| Avoid conflicting guidance | Removed legacy recovery directions. The optional advanced-JSON confirmation path remains distinct from automatic prose/row first estimates. |
| Test and iterate | Unit tests plus diagnostic Agent Mode cases in an isolated fevm clone; actual calculation outputs are compared with direct SQL. This is diagnostic coverage, not a claim of exhaustive benchmark accuracy. |
| Deploy/version as code | Instructions, serialized configuration, generated SQL, setup notebook and DAB remain synchronized. Existing feedback/GEPA workflow stays opt-in; this change does not promote the rejected GEPA candidate. |

## Responsibility boundaries

| Rule | Owner |
| --- | --- |
| Default quantities, identity generation, null preservation, invalid-value checks | `calculator/dcp_adapter.py` |
| RAG role allocation, tokens, initial indexing and pricing math | `notebooks/dcp_estimator.py`, expanded/audited by adapter |
| Expired/generic account-price fallback and provenance | `calculator/rate_refresh.py` |
| AWS rate selection and duplicate handling | `calculator/aws_rate_lookup.py` |
| Approved JSON aliases and token-unit translation | Agent translation, specified in `dcp_check_inputs` contract; strict calculator validation remains the backstop. These mappings are not claimed to be automatically normalized by the adapter. |
| Relevant area/field discovery | Agent plus `dcp_engine_input_requirements` / `dcp_intake_questions` |
| Human-friendly summary, questions, chart and disclosures | Short global instructions; requires conversational regression testing. |

Metric views are useful for reusable data aggregations. They do not replace this parameterized calculator, so no new metric view is necessary for this refactor. Engine support is conditional on compatible compute/model inputs and available rates; do not advertise all SKUs as calculable.

## Limits

The guide does not guarantee that shorter text will preserve every response. Conversation tests must verify actual behavior, particularly chart artifacts, exclusions, model-unit interpretation, mixed valid/invalid components and fallback disclosures. The validation workspace uses LIST_PRICES and has no account-price rows; synthetic fallback tests do not establish production account-price coverage. Existing internal helper functions remain registered for compatibility; pruning the registered surface is a separate change requiring dependency/example review.

## Diagnostic findings retained

Initial clone runs exposed stale runtime intake metadata and a missing-STRESS response. A later run included all four totals but changed the scenario set for a separate chart query; the final policy requires the same validated request and recurring-only chart data. Original failure artifacts remain under `benchmark/results/concise-policy-20261204/`.

The verifier now accepts identical totals re-queries (for visualization) while rejecting changed requests, and accepts a monthly-cost sentence under a single-scenario heading. Negative unit cases still reject wrong scenarios, wrong amounts and annual-only labels. Saved responses are reverified without new conversations when only the verifier changes.

Scenario selection: unrestricted prose omits the scenario array, letting the adapter apply its four-scenario default. Only explicit user JSON arrays and explicit prose restrictions produce a subset. This avoids having the conversational agent reconstruct a default already implemented in code.

## Validated result and remaining presentation gaps

Local suite: 87 tests pass; strict fevm bundle validation passes. Clone discovery, default-based batch calculation, explicit EXPECTED-only selection, conditional RAG planning and mixed five-engine financial results were verified. Numeric results were compared with direct calculator SQL. Valid saved responses were reverified after parser corrections; original failures were retained.

The final mixed-engine calculation returns LOW 89.78, EXPECTED 127.48, HIGH 286.18 and STRESS 480.12 USD/month. Its separate chart query still filters to LOW/EXPECTED/HIGH despite using the same validated JSON. Therefore this is a financial/routing pass, **not** full chart compliance. Wide native diagnostic tables also remain observable. The short policy requests the desired presentation but cannot enforce native rendering or every generated SQL projection. These issues remain open; do not claim all Genie behavior is compliant.

The shorter policy was applied to fevm agent `01f1dec23c071fe68b29cab8c42f3fe8` and verified by readback. Its post-deployment SQL reporting smoke test returned LOW 24.20, EXPECTED 48.40, HIGH 193.60 and STRESS 387.20 USD/month, all matching direct calculator output. No pricing refresh or calculator-formula change was performed.
