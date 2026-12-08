CREATE OR REPLACE TABLE __FQ__.dcp_rate_card (
  provider STRING, service STRING, sku STRING, unit STRING, region STRING, rate DOUBLE, status STRING, source STRING,
  effective_start STRING, effective_end STRING, observed_rate DOUBLE, notes STRING, billing_sku STRING, refreshed_at TIMESTAMP)
COMMENT 'The only rates the DCP calculator uses (one row per calculator RateRecord: provider, sku, unit, region). Databricks DBU rows are loaded from system.billing.account_prices (active regional: GOVERNED; generic or expired fallback: REFERENCE_ONLY) or system.billing.list_prices (REFERENCE_ONLY) by the rate refresh; AWS rows are the calculator reference registry. A missing or PENDING rate makes the line PENDING - the agent never substitutes a rate.'
-- @@
CREATE TABLE IF NOT EXISTS __FQ__.dcp_requests (
  use_case_id STRING, use_case_name STRING, request_json STRING, source STRING, loaded_at TIMESTAMP)
COMMENT 'One DCP calculator request per named use case: either {"preset": "<name>"} for a calculator preset (e.g. SEND_US01) or a full EstimateRequest JSON built from the intake. dcp_calc_* functions look use cases up here by id or business name.'
-- @@
CREATE OR REPLACE FUNCTION __FQ__.dcp_calc(request STRING, rates STRING, overrides STRING, named BOOLEAN)
RETURNS STRING
LANGUAGE PYTHON
COMMENT 'DCP Smart Estimation Calculator v4.0.2 (notebooks/dcp_estimator.py, embedded verbatim) as a Unity Catalog function. Runs the input check first (named = true: named use case, validate only; false: ad-hoc or pasted JSON, every required input; NULL: no check) and returns status NEEDS_INPUT with one question per missing or invalid input instead of pricing. Otherwise builds the request (preset or JSON, plus what-if overrides), prices it only with the supplied rate card, and returns the full result JSON or status REJECTED with the calculator validation errors. Internal: call through dcp_calc_totals / dcp_calc_line_items / dcp_calc_details.'
AS $$
import sys, types, textwrap
KEY = "a1f6ae001e"
DCP_SOURCE_0 = r'''
"""
DCP Smart Estimation Calculator - reusable core module
======================================================

Version: 4.0.2 (input-hardening update of 4.0.1; no change to any calculated figure)

PURPOSE
-------
Produce a repeatable, explainable *planning* estimate for a proposed workload from
structured inputs. This is an internal planning estimate, not an invoice or a
committed run rate.

HOW AN ESTIMATE FLOWS THROUGH THE CALCULATOR
--------------------------------------------
    Inputs -> Validation -> Rates -> Compute selection -> Engines -> Totals -> Confidence -> Output

FILE LAYOUT
-----------
    Part 1  Vocabulary          Status, treatment, evidence, and scenario constants
    Part 2  Rates               Rate records, model conversions, pricing providers
    Part 3  Inputs              EstimateRequest and its building blocks
    Part 4  Validation          Reject bad inputs before any math runs
    Part 5  Compute selection   Which Databricks compute option fits a workload
    Part 6  Engines             Five engines that turn inputs into priced line items
    Part 7  Orchestration       estimate(): runs the engines, totals, and confidence
    Part 8  Output              EstimateResult, tables, plain-language summary
    Part 9  Presets             SEND_US01, AI_RAG_MODEL_API, and the new-workload template
    Part 10 Databricks helpers  Optional live rates and historical calibration (Spark)

CORE vs ADD-ONS
---------------
Parts 1-8 are the core. They are pure Python, have no Spark or widget dependency,
and contain no customer-specific values. Part 9 holds presets: each preset only
*builds an EstimateRequest*; it never calculates. Part 10 is optional and only runs
inside Databricks.

USAGE
-----
    from dcp_estimator import estimate, load_preset, EstimateRequest, format_summary

    request = load_preset("SEND_US01")              # a known workload
    request = EstimateRequest.from_json(text)       # or a brand-new workload
    result = estimate(request)
    print(format_summary(result))

GUARDRAILS (apply everywhere)
-----------------------------
* Missing values stay PENDING. They are never silently treated as zero.
* A confirmed zero is different from a missing value.
* Rates must match exactly (provider, SKU, unit, region, effective date). No substitution.
* Recurring monthly costs and one-time costs are always kept separate.
* Every priced line carries its quantity, unit, rate, rate source, and formula.
* Planning assumptions are labeled as assumptions and lower the confidence rating.
* Same request + same rates + same calibration always gives the same result.
* Bad input fails with a clear ValueError that names the field, never a crash in the math.

CHANGE HISTORY
--------------
    4.0.2  Input hardening. Type checks on every numeric, true/false, and text field;
           null list sections mean none; clear errors for missing fields and invalid
           JSON; assumption overrides checked for shape and value; live account rates
           now match region, effective date, cloud, currency, and unit, read one named
           price column, and flag differences from the approved list. No calculated
           figure changed. Tests: 42 -> 51.
    4.0.1  Clean refactor of v3.9.1.14 BETA: one engine, one entry point, presets as inputs only.
"""

from __future__ import annotations

import json
import math
from dataclasses import asdict, dataclass, field, fields
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional, Protocol, Tuple

CALCULATOR_VERSION = "4.0.2"
DEFAULT_AS_OF = "2026-10-05"


# =============================================================================
# PART 1  VOCABULARY
# =============================================================================

SCENARIOS_ALL = ("LOW", "EXPECTED", "HIGH", "STRESS")
"""LOW / EXPECTED / HIGH form the planning range. STRESS is an operating sensitivity,
not a forecast."""

# Historical calibration returns 25th, 50th, and 75th percentiles. This maps each
# scenario to the percentile it uses.
SCENARIO_PERCENTILE_INDEX = {"LOW": 0, "EXPECTED": 1, "HIGH": 2, "STRESS": 2}


class RateStatus:
    GOVERNED = "GOVERNED"                      # confirmed account rate
    VALIDATED_OBSERVED = "VALIDATED_OBSERVED"  # validated from billing exports
    REFERENCE_ONLY = "REFERENCE_ONLY"          # planning fallback, flagged in output
    PENDING = "PENDING"                        # no usable rate; cost is not calculated

    USABLE = {GOVERNED, VALIDATED_OBSERVED, REFERENCE_ONLY}


class Treatment:
    INCLUDED = "INCLUDED"   # counted in totals
    PENDING = "PENDING"     # cannot be priced yet; listed, not counted, never zero
    EXCLUDED = "EXCLUDED"   # deliberately out of scope


class Recurrence:
    MONTHLY = "RECURRING_MONTHLY"
    ONE_TIME = "ONE_TIME"


class Evidence:
    """How well-supported a quantity is. Drives the overall confidence rating."""
    CONFIRMED = "CONFIRMED"                      # supplied and confirmed by the team, or measured
    RANGE_DERIVED = "RANGE_DERIVED"              # derived from a team-supplied low/high range
    PLANNING_ASSUMPTION = "PLANNING_ASSUMPTION"  # calculator default, proxy, or unconfirmed frequency

    ALL = (CONFIRMED, RANGE_DERIVED, PLANNING_ASSUMPTION)


WORKLOAD_TYPES = (
    "CONTINUOUS_STREAMING",
    "EVENT_DRIVEN_BATCH",
    "SCHEDULED_BATCH",
    "ML_TRAINING",
    "BATCH_SCORING",
)


# =============================================================================
# PART 2  RATES AND PRICING PROVIDERS
# =============================================================================

@dataclass(frozen=True)
class RateRecord:
    """One price for one billing unit.

    `rate` is USD per `unit`. Units that include a count, such as REQUEST_1000,
    mean the rate is per 1,000 requests.
    """
    provider: str               # DATABRICKS or AWS
    service: str                # JOBS, SQL, S3, KMS, DATASYNC, FOUNDATION_MODEL_API, ...
    sku: str                    # exact SKU or AWS usage type
    unit: str                   # DBU, GB, GB_MONTH, REQUEST_1000, REQUEST_10000, KEY_MONTH
    region: str
    rate: Optional[float]
    status: str
    source: str
    effective_start: str = "2026-01-01"
    effective_end: Optional[str] = None
    observed_rate: Optional[float] = None   # reference only, never applied by default
    notes: str = ""


@dataclass(frozen=True)
class ModelConversion:
    """Databricks DBUs consumed per 1 million tokens for one exact model."""
    model: str
    serving_mode: str
    account_sku: str
    input_dbu_per_million: Optional[float]
    output_dbu_per_million: Optional[float]
    cache_dbu_per_million: Optional[float]
    status: str
    source: str
    effective_start: str = "2026-09-21"
    effective_end: Optional[str] = None


@dataclass(frozen=True)
class RateQuote:
    """What a pricing provider returns for one lookup."""
    rate: Optional[float]
    status: str
    source: str
    warning: Optional[str] = None

    @property
    def usable(self) -> bool:
        return self.rate is not None and self.status in RateStatus.USABLE


DEFAULT_RATE_REGISTRY: Tuple[RateRecord, ...] = (
    # --- Databricks (account rates from system.billing.account_prices) --------------
    RateRecord("DATABRICKS", "JOBS", "ENTERPRISE_JOBS_SERVERLESS", "DBU", "US_EAST_1", 0.3465,
               RateStatus.GOVERNED, "system.billing.account_prices"),
    RateRecord("DATABRICKS", "SQL", "SQL_PRO", "DBU", "US_EAST_1", 0.4235,
               RateStatus.GOVERNED, "system.billing.account_prices"),
    RateRecord("DATABRICKS", "ALL_PURPOSE", "ENTERPRISE_ALL_PURPOSE_COMPUTE", "DBU", "US_EAST_1", 0.5005,
               RateStatus.GOVERNED, "system.billing.account_prices"),
    RateRecord("DATABRICKS", "ALL_PURPOSE", "ENTERPRISE_ALL_PURPOSE_SERVERLESS_COMPUTE", "DBU", "US_EAST_1", 0.7315,
               RateStatus.GOVERNED, "system.billing.account_prices"),
    RateRecord("DATABRICKS", "FOUNDATION_MODEL_API", "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE", "DBU", "US_EAST_1",
               0.0700, RateStatus.REFERENCE_ONLY, "Databricks public pricing cross-check",
               effective_start="2026-09-21",
               notes="Model account rate $0.07/DBU is a planning fallback until the exact account rate is resolved."),
    # --- AWS --------------------------------------------------------------------------
    RateRecord("AWS", "DATASYNC", "DataSync-Bytes", "GB", "US_EAST_1", 0.0125,
               RateStatus.VALIDATED_OBSERVED, "Cloudability validated sample", "2026-08-01",
               observed_rate=0.0095),
    RateRecord("AWS", "S3", "TimedStorage-ByteHrs", "GB_MONTH", "US_EAST_1", 0.023,
               RateStatus.REFERENCE_ONLY, "AWS S3 Standard list planning rate", "2026-08-01",
               observed_rate=0.02105655,
               notes="S3 storage uses the $0.023 list rate (matches the presented SEND figure); "
                     "Cloudability observed $0.0211. Standard to be decided."),
    RateRecord("AWS", "S3", "Requests-Tier1", "REQUEST_1000", "US_EAST_1", 0.005,
               RateStatus.VALIDATED_OBSERVED, "Cloudability August 2026 export", "2026-08-01",
               observed_rate=0.0038, notes="Write, copy, list requests."),
    RateRecord("AWS", "S3", "Requests-Tier2", "REQUEST_1000", "US_EAST_1", 0.0004,
               RateStatus.VALIDATED_OBSERVED, "Cloudability August 2026 export", "2026-08-01",
               observed_rate=0.000304, notes="Read requests."),
    RateRecord("AWS", "KMS", "KMS-Requests", "REQUEST_10000", "US_EAST_1", 0.03,
               RateStatus.VALIDATED_OBSERVED, "Cloudability validated sample", "2026-08-01",
               observed_rate=0.0228),
    RateRecord("AWS", "KMS", "KMS-Keys", "KEY_MONTH", "US_EAST_1", 1.00,
               RateStatus.VALIDATED_OBSERVED, "Cloudability validated sample", "2026-08-01",
               observed_rate=0.76),
)

DEFAULT_MODEL_CONVERSIONS: Tuple[ModelConversion, ...] = (
    ModelConversion("gpt-5.4-nano", "PAY_PER_TOKEN", "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE",
                    2.857, 17.857, 0.286, RateStatus.GOVERNED, "Databricks public pricing 2026-09-22"),
    ModelConversion("gte-large-en", "PAY_PER_TOKEN", "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE",
                    1.857, 0.0, None, RateStatus.GOVERNED, "Databricks public pricing 2026-09-22"),
    ModelConversion("gpt-5-4", "PAY_PER_TOKEN", "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE",
                    35.714, 214.286, 3.571, RateStatus.GOVERNED,
                    "Databricks public pricing 2026-09-22 (GPT-5.4 standard short context)"),
    ModelConversion("claude-sonnet-4-6", "PAY_PER_TOKEN", "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE",
                    42.857, 214.286, 4.286, RateStatus.GOVERNED, "Databricks public pricing 2026-09-22"),
)


class PricingProvider(Protocol):
    """Anything that can answer rate and model-conversion questions.

    The engines only talk to this interface. To add the AWS Pricing Calculator API,
    implement a provider for AWS lookups and combine it with the registry using
    CompositePricingProvider. No engine code changes.
    """

    def get_rate(self, provider: str, sku: str, unit: str, region: str) -> RateQuote: ...

    def get_model_conversion(self, model: str, serving_mode: str) -> Tuple[Optional[ModelConversion], Optional[str]]: ...


def _is_effective(start: str, end: Optional[str], as_of: str) -> bool:
    return start <= as_of and (end is None or as_of < end)


class RegistryPricingProvider:
    """Default provider: exact-match lookups against the versioned registries."""

    def __init__(self, rates=DEFAULT_RATE_REGISTRY, conversions=DEFAULT_MODEL_CONVERSIONS,
                 as_of: str = DEFAULT_AS_OF):
        self.rates = tuple(rates)
        self.conversions = tuple(conversions)
        self.as_of = as_of

    def get_rate(self, provider, sku, unit, region) -> RateQuote:
        key = tuple(x.upper() for x in (provider, sku, unit, region))
        matches = [r for r in self.rates
                   if (r.provider.upper(), r.sku.upper(), r.unit.upper(), r.region.upper()) == key
                   and _is_effective(r.effective_start, r.effective_end, self.as_of)]
        if len(matches) != 1:
            return RateQuote(None, RateStatus.PENDING, "",
                             f"No single exact rate for {provider}/{sku}/{unit}/{region} "
                             f"(matches={len(matches)}). No substitution allowed.")
        r = matches[0]
        if r.status not in RateStatus.USABLE or r.rate is None:
            return RateQuote(None, RateStatus.PENDING, r.source, f"Rate {sku} is not usable ({r.status}).")
        warning = r.notes if r.status == RateStatus.REFERENCE_ONLY else None
        return RateQuote(float(r.rate), r.status, r.source, warning)

    def get_model_conversion(self, model, serving_mode):
        matches = [c for c in self.conversions
                   if c.model == model and c.serving_mode == serving_mode
                   and _is_effective(c.effective_start, c.effective_end, self.as_of)]
        if len(matches) != 1:
            return None, f"No single exact conversion for model {model!r} ({serving_mode}). No substitute model allowed."
        c = matches[0]
        if c.status not in (RateStatus.GOVERNED, RateStatus.VALIDATED_OBSERVED):
            return None, f"Conversion for {model!r} is {c.status}; not publishable."
        return c, None


class CompositePricingProvider:
    """Ask the primary provider first; fall back when it returns PENDING.

    Example (future):
        provider = CompositePricingProvider(AwsPricingApiProvider(...), RegistryPricingProvider())
    """

    def __init__(self, primary: PricingProvider, fallback: PricingProvider):
        self.primary, self.fallback = primary, fallback

    def get_rate(self, provider, sku, unit, region) -> RateQuote:
        quote = self.primary.get_rate(provider, sku, unit, region)
        return quote if quote.usable else self.fallback.get_rate(provider, sku, unit, region)

    def get_model_conversion(self, model, serving_mode):
        conv, warn = self.primary.get_model_conversion(model, serving_mode)
        return (conv, warn) if conv is not None else self.fallback.get_model_conversion(model, serving_mode)


class AwsPricingApiProvider:
    """Placeholder for the AWS Pricing Calculator API adapter (not yet implemented).

    Contract: receives the same (provider, sku, unit, region) lookup and returns a
    RateQuote in USD per the requested unit. Until connectivity, authentication, and
    service-code mapping are validated, it returns PENDING so the registry is used.
    """

    def get_rate(self, provider, sku, unit, region) -> RateQuote:
        return RateQuote(None, RateStatus.PENDING, "AWS Pricing Calculator API",
                         "AWS pricing adapter not implemented yet.")

    def get_model_conversion(self, model, serving_mode):
        return None, "AWS pricing adapter does not provide model conversions."


# =============================================================================
# PART 3  INPUTS
# =============================================================================

@dataclass
class ProcessingComponent:
    """One Databricks data-processing workload (streaming or batch).

    `dbu_per_hour` optionally fixes compute intensity per scenario for this component,
    for example {"EXPECTED": 1.0, "HIGH": 1.5}. When set it takes priority over both
    historical calibration and calculator defaults, so a presented estimate stays
    reproducible. `dbu_per_hour_basis` and `dbu_per_hour_evidence` say where it came from.
    """
    component_id: str
    name: str
    workload_type: str                       # one of WORKLOAD_TYPES
    quantity: int = 1                        # number of identical copies
    pattern: str = "TBD"                     # CONTINUOUS, SCHEDULED, AS_NEEDED, ...
    runtime_hours_low: Optional[float] = None       # per run (batch only)
    runtime_hours_expected: Optional[float] = None
    runtime_hours_high: Optional[float] = None
    runs_per_month: Optional[float] = None   # confirmed frequency; None = unconfirmed
    dbu_per_hour: Optional[Dict[str, float]] = None
    dbu_per_hour_basis: str = ""
    dbu_per_hour_evidence: str = Evidence.PLANNING_ASSUMPTION
    requires_gpu: bool = False
    requires_custom_runtime: bool = False
    requires_custom_networking: bool = False
    declarative_pipeline_preferred: bool = False
    streaming_mode: str = "UNCONFIRMED"      # TRUE_CONTINUOUS_LOW_LATENCY, INCREMENTAL_AVAILABLE_NOW, UNCONFIRMED
    latency_requirement: str = "UNCONFIRMED" # SECONDS, MINUTES_OR_MORE, UNCONFIRMED
    evidence: str = ""


@dataclass
class SqlReporting:
    """Dashboard and ad hoc SQL usage."""
    component_id: str
    name: str
    concurrent_users: int
    working_days_per_month: int = 22
    total_users: Optional[int] = None
    evidence: str = ""


@dataclass
class DataTransfer:
    """Inbound data movement priced with AWS DataSync."""
    daily_gb_low: Optional[float] = None
    daily_gb_expected: Optional[float] = None
    daily_gb_high: Optional[float] = None
    transfer_days_per_month: int = 22
    initial_transfer_gb: Optional[float] = None   # one-time migration; None = not modeled
    evidence: str = ""


@dataclass
class AwsStorage:
    """S3 storage, S3 requests, and KMS encryption for the workload's data."""
    retained_tb: Optional[float] = None
    files_per_day: Optional[float] = None
    encrypted_files_per_day: float = 0.0
    kms_keys: float = 0.0
    days_per_month: int = 30
    s3_write_requests_per_file: Optional[float] = 1.0   # assumption unless confirmed
    s3_read_requests_per_file: Optional[float] = None   # None = read pattern unknown -> PENDING
    kms_requests_per_encrypted_file: Optional[float] = 1.0
    request_assumptions_confirmed: bool = False
    evidence: str = ""


@dataclass
class ModelEndpoint:
    """One recurring model-serving call pattern billed per token."""
    component_id: str
    model: str
    role: str
    calls_per_day: float
    input_tokens_low: Optional[float] = None      # per call
    input_tokens_expected: Optional[float] = None
    input_tokens_high: Optional[float] = None
    output_tokens_low: Optional[float] = None
    output_tokens_expected: Optional[float] = None
    output_tokens_high: Optional[float] = None
    serving_mode: str = "PAY_PER_TOKEN"
    evidence: str = ""


@dataclass
class OneTimeModelJob:
    """A one-time token workload, such as initial corpus indexing."""
    component_id: str
    model: str
    description: str
    input_tokens_low: Optional[float] = None      # total, not per call
    input_tokens_high: Optional[float] = None
    output_tokens_low: Optional[float] = None
    output_tokens_high: Optional[float] = None
    api_calls: Optional[float] = None
    serving_mode: str = "PAY_PER_TOKEN"


@dataclass
class PlanningAssumptions:
    """Calculator defaults used when the team has not confirmed a value.

    Every use of these values is labeled PLANNING_ASSUMPTION in the output.
    Override per request when better evidence exists.
    """
    continuous_hours_per_month: float = 730.0     # 365 days x 24 hours / 12 months
    continuous_dbu_per_hour: Dict[str, float] = field(
        default_factory=lambda: {"LOW": 0.5, "EXPECTED": 1.0, "HIGH": 1.5, "STRESS": 2.0})
    batch_dbu_per_hour: float = 1.0
    unconfirmed_event_runs_per_month: Dict[str, float] = field(
        default_factory=lambda: {"LOW": 0, "EXPECTED": 1, "HIGH": 1, "STRESS": 4})
    sql_dbu_per_hour_per_band: float = 4.0
    sql_active_hours_per_day: Dict[str, float] = field(
        default_factory=lambda: {"LOW": 0.5, "EXPECTED": 1.0, "HIGH": 2.0, "STRESS": 4.0})
    sql_concurrency_factor: Dict[str, float] = field(
        default_factory=lambda: {"LOW": 0.5, "EXPECTED": 1.0, "HIGH": 1.5, "STRESS": 2.0})
    sql_users_per_capacity_band: int = 10
    model_stress_call_multiplier: float = 1.25
    min_calibration_peers: int = 3


@dataclass
class EstimateRequest:
    """Everything the calculator needs for one estimate. Every section is optional;
    the calculator only runs the engines whose inputs are present.

    `calibration_allowed=False` freezes the estimate: historical calibration is ignored
    even if supplied. Use it for estimates that have already been presented.
    """
    use_case_id: str
    use_case_name: str
    scenarios: List[str] = field(default_factory=lambda: ["LOW", "EXPECTED", "HIGH"])
    region: str = "US_EAST_1"
    processing: List[ProcessingComponent] = field(default_factory=list)
    sql: Optional[SqlReporting] = None
    transfer: Optional[DataTransfer] = None
    storage: Optional[AwsStorage] = None
    model_endpoints: List[ModelEndpoint] = field(default_factory=list)
    model_days_per_month: int = 30
    one_time_model_jobs: List[OneTimeModelJob] = field(default_factory=list)
    assumptions: PlanningAssumptions = field(default_factory=PlanningAssumptions)
    calibration_allowed: bool = True
    scope_included: List[str] = field(default_factory=list)
    scope_excluded: List[str] = field(default_factory=list)
    notes: List[str] = field(default_factory=list)
    metadata: Dict[str, Any] = field(default_factory=dict)

    # ---- serialization (lets an agent, a form, or a JSON file create a request) ----
    def to_dict(self) -> Dict[str, Any]:
        return asdict(self)

    def to_json(self, indent: int = 2) -> str:
        return json.dumps(self.to_dict(), indent=indent)

    @classmethod
    def from_dict(cls, data: Dict[str, Any]) -> "EstimateRequest":
        if not isinstance(data, dict):
            raise ValueError(f"Request must be a JSON object, got {type(data).__name__}.")
        d = {k: v for k, v in data.items() if not k.startswith("_")}
        _reject_unknown(cls, d, "request")
        # null and missing lists both mean "none"; a non-list is an input error.
        for key, typ in (("processing", ProcessingComponent), ("model_endpoints", ModelEndpoint),
                         ("one_time_model_jobs", OneTimeModelJob)):
            items = d.get(key)
            if items is None:
                items = []
            if not isinstance(items, list):
                raise ValueError(f"{key} must be a list (got {type(items).__name__}).")
            d[key] = [_build(typ, x, f"{key}[{n}]") for n, x in enumerate(items)]
        for key in ("scenarios", "scope_included", "scope_excluded", "notes"):
            if key in d and d[key] is None:
                d.pop(key)
            elif key in d and not isinstance(d[key], list):
                raise ValueError(f"{key} must be a list (got {d[key]!r}).")
        if "metadata" in d and d["metadata"] is None:
            d.pop("metadata")
        for key, typ in (("sql", SqlReporting), ("transfer", DataTransfer), ("storage", AwsStorage)):
            if d.get(key) is not None:
                d[key] = _build(typ, d[key], key)
        d["assumptions"] = _build_assumptions(d.get("assumptions"))
        _require_strings(cls, d, "request")
        return cls(**d)

    @classmethod
    def from_json(cls, text: str) -> "EstimateRequest":
        try:
            data = json.loads(text)
        except json.JSONDecodeError as e:
            raise ValueError(f"Not valid JSON: {e.msg} at line {e.lineno}, column {e.colno}.") from None
        return cls.from_dict(data)


def _reject_unknown(typ, data: Dict[str, Any], label: str) -> None:
    allowed = {f.name for f in fields(typ)}
    unknown = [k for k in data if k not in allowed and not k.startswith("_")]
    if unknown:
        raise ValueError(f"Unknown field(s) in {label}: {unknown}")


def _required_fields(typ) -> List[str]:
    from dataclasses import MISSING
    return [f.name for f in fields(typ) if f.default is MISSING and f.default_factory is MISSING]


def _require_strings(typ, data: Dict[str, Any], label: str) -> None:
    missing = [k for k in _required_fields(typ) if data.get(k) is None]
    if missing:
        raise ValueError(f"Missing required field(s) in {label}: {missing}")


def _build(typ, data: Any, label: Optional[str] = None):
    label = label or typ.__name__
    if not isinstance(data, dict):
        raise ValueError(f"{label} must be a JSON object (got {type(data).__name__}).")
    clean = {k: v for k, v in data.items() if not k.startswith("_")}
    _reject_unknown(typ, clean, label)
    _require_strings(typ, clean, label)
    return typ(**clean)


def _build_assumptions(overrides: Any) -> "PlanningAssumptions":
    """Apply optional overrides to the calculator defaults. Scenario maps are merged, so
    {"batch_dbu_per_hour": 2.0} or {"sql_active_hours_per_day": {"HIGH": 3}} both work.
    A scenario map cannot be replaced by a single number, and vice versa."""
    base = PlanningAssumptions()
    if overrides is None:
        return base
    if not isinstance(overrides, dict):
        raise ValueError(f"assumptions must be a JSON object (got {type(overrides).__name__}).")
    for k, v in overrides.items():
        if k.startswith("_"):
            continue
        if not hasattr(base, k):
            raise ValueError(f"Unknown planning assumption: {k}")
        current = getattr(base, k)
        if isinstance(current, dict):
            if not isinstance(v, dict):
                raise ValueError(f"assumptions.{k} must be a scenario map such as "
                                 f'{{"EXPECTED": 1.0, "HIGH": 1.5}} (got {v!r}).')
            setattr(base, k, {**current, **v})
        else:
            if isinstance(v, (dict, list)):
                raise ValueError(f"assumptions.{k} must be a single number (got {v!r}).")
            setattr(base, k, v)
    return base


# =============================================================================
# PART 4  VALIDATION
# =============================================================================

def _type_text(f_) -> str:
    return f_.type if isinstance(f_.type, str) else getattr(f_.type, "__name__", str(f_.type))


def _is_numeric_field(f_) -> bool:
    t = _type_text(f_)
    return ("float" in t or t in ("int", "Optional[int]")) and "Dict" not in t and "List" not in t and "Tuple" not in t


def _is_bool_field(f_) -> bool:
    return _type_text(f_) == "bool"


def _is_str_field(f_) -> bool:
    return _type_text(f_) == "str"


def validate_request(req: EstimateRequest) -> None:
    """Raise ValueError listing every problem found. Missing optional values are fine.
    Rejected: negative or non-finite numbers, numbers or true/false typed as text,
    unknown workload types, unknown scenarios, duplicate IDs, and invalid planning
    assumptions (wrong shape, missing scenario, negative value, zero users per band)."""
    errors: List[str] = []

    def nonneg(label, value):
        if value is None:
            return
        if isinstance(value, bool) or not isinstance(value, (int, float)) or value < 0 or not math.isfinite(value):
            errors.append(f"{label} must be a non-negative number (got {value!r})")

    def check_numeric_fields(obj, label):
        """Every field declared as a number must hold a number. Text such as "30" is
        rejected with a clear message instead of failing later inside the math."""
        for f_ in fields(obj):
            if _is_numeric_field(f_):
                nonneg(f"{label}.{f_.name}", getattr(obj, f_.name))
            elif _is_bool_field(f_) and not isinstance(getattr(obj, f_.name), bool):
                errors.append(f"{label}.{f_.name} must be true or false (got {getattr(obj, f_.name)!r})")
            elif _is_str_field(f_) and not isinstance(getattr(obj, f_.name), str):
                errors.append(f"{label}.{f_.name} must be text (got {getattr(obj, f_.name)!r})")

    bad = [s for s in req.scenarios if s not in SCENARIOS_ALL]
    if bad or not req.scenarios:
        errors.append(f"scenarios must be a non-empty subset of {SCENARIOS_ALL} (got {req.scenarios})")

    ids: List[str] = []
    for c in req.processing:
        ids.append(c.component_id)
        if c.workload_type not in WORKLOAD_TYPES:
            errors.append(f"{c.component_id}: workload_type must be one of {WORKLOAD_TYPES}")
        check_numeric_fields(c, c.component_id)
        if c.dbu_per_hour is not None:
            for k, v in c.dbu_per_hour.items():
                if k not in SCENARIOS_ALL:
                    errors.append(f"{c.component_id}.dbu_per_hour has unknown scenario {k!r}")
                nonneg(f"{c.component_id}.dbu_per_hour[{k}]", v)
        if c.dbu_per_hour_evidence not in Evidence.ALL:
            errors.append(f"{c.component_id}.dbu_per_hour_evidence must be one of {Evidence.ALL}")
    if req.sql:
        ids.append(req.sql.component_id)
        check_numeric_fields(req.sql, "sql")
    if req.transfer:
        check_numeric_fields(req.transfer, "transfer")
    if req.storage:
        check_numeric_fields(req.storage, "storage")
    for e in req.model_endpoints:
        ids.append(e.component_id)
        check_numeric_fields(e, e.component_id)
    for j in req.one_time_model_jobs:
        ids.append(j.component_id)
        check_numeric_fields(j, j.component_id)
    nonneg("model_days_per_month", req.model_days_per_month)

    a = req.assumptions
    if not isinstance(a, PlanningAssumptions):
        errors.append("assumptions must be a PlanningAssumptions object")
    else:
        for f_ in fields(a):
            v = getattr(a, f_.name)
            if isinstance(v, dict):
                for sc in SCENARIOS_ALL:
                    if sc not in v:
                        errors.append(f"assumptions.{f_.name} is missing scenario {sc}")
                for k, x in v.items():
                    if k not in SCENARIOS_ALL:
                        errors.append(f"assumptions.{f_.name} has unknown scenario {k!r}")
                    nonneg(f"assumptions.{f_.name}[{k}]", x)
            else:
                nonneg(f"assumptions.{f_.name}", v)
        if isinstance(a.sql_users_per_capacity_band, (int, float)) and a.sql_users_per_capacity_band <= 0:
            errors.append("assumptions.sql_users_per_capacity_band must be greater than zero")
    dupes = sorted({i for i in ids if ids.count(i) > 1})
    if dupes:
        errors.append(f"Duplicate component IDs: {dupes}")
    if errors:
        raise ValueError("Invalid estimate request:\n  - " + "\n  - ".join(errors))


# =============================================================================
# PART 5  COMPUTE SELECTION
# =============================================================================

@dataclass(frozen=True)
class ComputeOption:
    name: str
    workload_types: Tuple[str, ...]
    base_score: int
    sku: Optional[str]      # None = cost inputs still required (not priced by this calculator yet)
    verified: bool


COMPUTE_OPTIONS: Tuple[ComputeOption, ...] = (
    ComputeOption("JOBS_SERVERLESS", ("CONTINUOUS_STREAMING", "SCHEDULED_BATCH", "EVENT_DRIVEN_BATCH",
                                      "ML_TRAINING", "BATCH_SCORING"), 70, "ENTERPRISE_JOBS_SERVERLESS", True),
    ComputeOption("CLASSIC_JOBS_COMPUTE", ("CONTINUOUS_STREAMING", "SCHEDULED_BATCH", "EVENT_DRIVEN_BATCH",
                                           "ML_TRAINING", "BATCH_SCORING"), 45, None, True),
    ComputeOption("SERVERLESS_PIPELINE", ("CONTINUOUS_STREAMING", "SCHEDULED_BATCH"), 55, None, False),
    ComputeOption("GPU_JOBS_COMPUTE", ("ML_TRAINING", "BATCH_SCORING"), 35, None, False),
)


@dataclass
class ComputeDecision:
    component_id: str
    selected: str
    alternative: Optional[str]
    score: Optional[int]
    confidence: str
    status: str
    sku: Optional[str]
    eligible: List[str]
    streaming_decision: str = "NOT_APPLICABLE"


def recommend_compute(c: ProcessingComponent) -> ComputeDecision:
    """Choose the Databricks compute option for one processing component. Rule-based and
    deterministic: the same component always gets the same decision.

    Streaming rules (in order):
      1. Custom runtime or networking  -> CLASSIC_JOBS_COMPUTE (DBU plus AWS cost inputs required)
      2. Low latency or declarative    -> SERVERLESS_PIPELINE (pipeline rate required)
      3. Incremental / minutes latency -> JOBS_SERVERLESS
      4. Unconfirmed                   -> JOBS_SERVERLESS as a visible pricing proxy
    Other workloads are scored against COMPUTE_OPTIONS; highest score wins, ties by name.
    """
    cid = c.component_id
    if c.workload_type == "CONTINUOUS_STREAMING":
        all_three = ["SERVERLESS_PIPELINE", "JOBS_SERVERLESS", "CLASSIC_JOBS_COMPUTE"]
        if c.requires_custom_runtime or c.requires_custom_networking:
            return ComputeDecision(cid, "CLASSIC_JOBS_COMPUTE", "SERVERLESS_PIPELINE", 90, "MEDIUM",
                                   "CUSTOM_REQUIREMENT_COST_INPUTS_REQUIRED", None, all_three, "CUSTOM_REQUIREMENTS")
        if (c.streaming_mode == "TRUE_CONTINUOUS_LOW_LATENCY" or c.latency_requirement == "SECONDS"
                or c.declarative_pipeline_preferred):
            return ComputeDecision(cid, "SERVERLESS_PIPELINE", "JOBS_SERVERLESS", 90, "HIGH",
                                   "PIPELINE_RATE_REQUIRED", None, all_three, "TRUE_CONTINUOUS_LOW_LATENCY")
        if c.streaming_mode == "INCREMENTAL_AVAILABLE_NOW" or c.latency_requirement == "MINUTES_OR_MORE":
            return ComputeDecision(cid, "JOBS_SERVERLESS", "SERVERLESS_PIPELINE", 90, "HIGH",
                                   "COST_MODEL_READY", "ENTERPRISE_JOBS_SERVERLESS", all_three,
                                   "INCREMENTAL_AVAILABLE_NOW")
        return ComputeDecision(cid, "JOBS_SERVERLESS", "SERVERLESS_PIPELINE", 70, "MEDIUM",
                               "PRICING_PROXY_PENDING_STREAMING_CLASSIFICATION", "ENTERPRISE_JOBS_SERVERLESS",
                               all_three, "UNCONFIRMED")

    scored = []
    custom = c.requires_custom_runtime or c.requires_custom_networking
    for o in COMPUTE_OPTIONS:
        if c.workload_type not in o.workload_types:
            continue
        score = o.base_score
        if o.name == "JOBS_SERVERLESS":
            if c.pattern in ("CONTINUOUS", "SCHEDULED", "AS_NEEDED"):
                score += 15
            if custom:
                score -= 45
            if c.requires_gpu:
                score -= 40
        elif o.name == "CLASSIC_JOBS_COMPUTE":
            score += 45 if custom else -15
        elif o.name == "SERVERLESS_PIPELINE":
            score += 35 if c.declarative_pipeline_preferred else -20
        elif o.name == "GPU_JOBS_COMPUTE":
            score += 50 if c.requires_gpu else -50
        scored.append((score, o))
    if not scored:
        return ComputeDecision(cid, "ARCHITECTURE_REVIEW_REQUIRED", None, None, "LOW", "NO_ELIGIBLE_OPTION", None, [])
    scored.sort(key=lambda x: (-x[0], x[1].name))
    best_score, best = scored[0]
    confidence = "HIGH" if best_score >= 85 and best.verified else ("MEDIUM" if best_score >= 60 else "LOW")
    status = "COST_MODEL_READY" if best.sku else "RECOMMENDATION_READY_COST_INPUTS_REQUIRED"
    return ComputeDecision(cid, best.name, scored[1][1].name if len(scored) > 1 else None, best_score,
                           confidence, status, best.sku, [o.name for _, o in scored])


# =============================================================================
# PART 6  ENGINES
# Each engine turns one section of the request into LineItems. Engines never total.
# =============================================================================

@dataclass
class LineItem:
    scenario: str
    component_id: str
    engine: str
    description: str
    quantity: Optional[float]
    unit: str
    rate: Optional[float]
    rate_status: str
    rate_source: str
    cost_usd: Optional[float]
    recurrence: str
    treatment: str
    evidence: str
    basis: str
    formula: str
    warnings: List[str] = field(default_factory=list)


@dataclass
class CalibrationData:
    """Optional historical reference points from comparable workloads.

    Percentile tuples are (p25, p50, p75). Build with calibrate_from_system_tables()
    inside Databricks, or leave as None to use planning assumptions only.
    """
    continuous_peers: int = 0
    continuous_monthly_dbu: Tuple[Optional[float], Optional[float], Optional[float]] = (None, None, None)
    batch_peers: int = 0
    batch_dbu_per_hour: Tuple[Optional[float], Optional[float], Optional[float]] = (None, None, None)
    sql_peers: int = 0
    sql_monthly_dbu: Tuple[Optional[float], Optional[float], Optional[float]] = (None, None, None)
    ten_concurrent_users_validated: Optional[bool] = None
    peak_concurrent_statements: Optional[int] = None
    source: str = ""


def _fmt(x: float) -> str:
    """Readable number for formulas: no scientific notation."""
    if x == int(x):
        return f"{int(x):,}"
    return f"{x:,.4f}".rstrip("0").rstrip(".")


def _price(scenario, component_id, engine, description, quantity, unit, provider_name, sku, region,
           pricing: PricingProvider, recurrence, evidence, basis, formula_prefix, extra_warnings=None) -> LineItem:
    """Shared pricing step: quantity x exact rate. Missing quantity or rate -> PENDING."""
    warnings = list(extra_warnings or [])
    if quantity is None:
        return LineItem(scenario, component_id, engine, description, None, unit, None, RateStatus.PENDING, "",
                        None, recurrence, Treatment.PENDING, evidence, basis,
                        f"{formula_prefix}: quantity missing", warnings + ["Missing quantity remains pending, not zero."])
    quote = pricing.get_rate(provider_name, sku, unit, region)
    if quote.warning:
        warnings.append(quote.warning)
    if not quote.usable:
        return LineItem(scenario, component_id, engine, description, quantity, unit, None, quote.status,
                        quote.source, None, recurrence, Treatment.PENDING, evidence, basis,
                        f"{formula_prefix}: rate pending", warnings)
    cost = quantity * quote.rate
    return LineItem(scenario, component_id, engine, description, quantity, unit, quote.rate, quote.status,
                    quote.source, cost, recurrence, Treatment.INCLUDED, evidence, basis,
                    f"{formula_prefix} = {_fmt(quantity)} {unit} x ${quote.rate:g}/{unit} = ${cost:,.2f}", warnings)


def _pending(scenario, component_id, engine, description, unit, recurrence, basis, reason) -> LineItem:
    return LineItem(scenario, component_id, engine, description, None, unit, None, RateStatus.PENDING, "", None,
                    recurrence, Treatment.PENDING, Evidence.PLANNING_ASSUMPTION, basis, reason, [reason])


def _by_scenario(sc, low, expected, high):
    return {"LOW": low, "EXPECTED": expected, "HIGH": high, "STRESS": high}[sc]


def _calibrated(values, peers, sc, minimum):
    if values is None or peers < minimum:
        return None
    return values[SCENARIO_PERCENTILE_INDEX[sc]]


# ---- 6.1 Data processing ----------------------------------------------------------------

def engine_data_processing(req: EstimateRequest, pricing: PricingProvider,
                           calibration: Optional[CalibrationData]) -> Tuple[List[LineItem], List[ComputeDecision]]:
    """Databricks DBUs for streaming and batch processing components.

    Intensity priority for each component and scenario:
        1. component.dbu_per_hour (fixed by the team or locked from a presented estimate)
        2. historical calibration (only if supplied, allowed, and >= min peers)
        3. calculator planning default
    Continuous: 730 hours x DBU/hour (or calibrated monthly DBUs).
    Batch:      runs/month x runtime/run x DBU/hour. Unconfirmed event-driven frequency
                uses the planning default number of runs and is labeled as an assumption.
    """
    a = req.assumptions
    items: List[LineItem] = []
    decisions = [recommend_compute(c) for c in req.processing]
    minimum = a.min_calibration_peers
    for c, d in zip(req.processing, decisions):
        for sc in req.scenarios:
            desc = f"{c.name} ({d.selected})"
            if d.sku is None:
                items.append(_pending(sc, c.component_id, "DATA_PROCESSING", desc, "DBU", Recurrence.MONTHLY,
                                      d.status, f"{d.selected} selected; cost inputs required before pricing."))
                continue
            fixed = (c.dbu_per_hour or {}).get(sc)

            if c.workload_type == "CONTINUOUS_STREAMING":
                hours = a.continuous_hours_per_month
                hist = _calibrated(calibration.continuous_monthly_dbu if calibration else None,
                                   calibration.continuous_peers if calibration else 0, sc, minimum)
                if fixed is not None:
                    dbu, ev = hours * fixed * c.quantity, c.dbu_per_hour_evidence
                    basis = c.dbu_per_hour_basis or "TEAM_FIXED_DBU_PER_HOUR"
                    formula = f"{_fmt(hours)} h x {_fmt(fixed)} DBU/h x {c.quantity}"
                elif hist is not None:
                    dbu, ev, basis = hist * c.quantity, Evidence.CONFIRMED, "HISTORICALLY_CALIBRATED"
                    formula = f"calibrated {_fmt(hist)} DBU/month x {c.quantity}"
                else:
                    rate_h = a.continuous_dbu_per_hour[sc]
                    dbu, ev = hours * rate_h * c.quantity, Evidence.PLANNING_ASSUMPTION
                    basis = "PLANNING_DEFAULT_DBU_PER_HOUR"
                    formula = f"{_fmt(hours)} h x {_fmt(rate_h)} DBU/h x {c.quantity}"
                if d.streaming_decision == "UNCONFIRMED":
                    basis += " | JOBS_SERVERLESS_PRICING_PROXY_PENDING_STREAMING_CLASSIFICATION"
                items.append(_price(sc, c.component_id, "DATA_PROCESSING", desc, dbu, "DBU", "DATABRICKS",
                                    d.sku, req.region, pricing, Recurrence.MONTHLY, ev, basis, formula))
                continue

            # ---- Batch workloads ----
            runtime = _by_scenario(sc, c.runtime_hours_low, c.runtime_hours_expected, c.runtime_hours_high)
            if c.runs_per_month is not None:
                runs, runs_ev = c.runs_per_month, Evidence.CONFIRMED
            elif c.workload_type == "EVENT_DRIVEN_BATCH":
                runs, runs_ev = a.unconfirmed_event_runs_per_month[sc], Evidence.PLANNING_ASSUMPTION
            else:
                runs, runs_ev = None, Evidence.PLANNING_ASSUMPTION
            if runtime is None or runs is None:
                missing = "runtime per run" if runtime is None else "runs per month"
                items.append(_pending(sc, c.component_id, "DATA_PROCESSING", desc, "DBU", Recurrence.MONTHLY,
                                      "INPUT_REQUIRED", f"{c.component_id}: {missing} is required."))
                continue
            hist = _calibrated(calibration.batch_dbu_per_hour if calibration else None,
                               calibration.batch_peers if calibration else 0, sc, minimum)
            if fixed is not None:
                dbu_per_hour, rate_ev = fixed, c.dbu_per_hour_evidence
                rate_basis = c.dbu_per_hour_basis or "TEAM_FIXED_DBU_PER_HOUR"
            elif hist is not None:
                dbu_per_hour, rate_ev, rate_basis = hist, Evidence.CONFIRMED, "HISTORICALLY_CALIBRATED_DBU_PER_HOUR"
            else:
                dbu_per_hour, rate_ev, rate_basis = a.batch_dbu_per_hour, Evidence.PLANNING_ASSUMPTION, "PLANNING_DEFAULT_DBU_PER_HOUR"
            dbu = runs * runtime * dbu_per_hour * c.quantity
            basis = "NO_RUN_MODELED" if runs == 0 else rate_basis
            if runs_ev == Evidence.PLANNING_ASSUMPTION and runs > 0:
                basis += " | RUN_FREQUENCY_UNCONFIRMED"
            # Weakest evidence wins: frequency and intensity must both be confirmed.
            ev = Evidence.CONFIRMED if (runs_ev == Evidence.CONFIRMED and rate_ev == Evidence.CONFIRMED) else Evidence.PLANNING_ASSUMPTION
            warn = (["No run modeled in this scenario; this is not a forecast of zero cost."] if runs == 0 else [])
            items.append(_price(sc, c.component_id, "DATA_PROCESSING", desc, dbu, "DBU", "DATABRICKS", d.sku,
                                req.region, pricing, Recurrence.MONTHLY, ev, basis,
                                f"{_fmt(runs)} runs x {_fmt(runtime)} h x {_fmt(dbu_per_hour)} DBU/h x {c.quantity}", warn))
    return items, decisions


# ---- 6.2 SQL reporting -------------------------------------------------------------------

def engine_sql(req: EstimateRequest, pricing: PricingProvider,
               calibration: Optional[CalibrationData]) -> List[LineItem]:
    """SQL Pro DBUs for reporting.

    Planning formula: active hours/day x working days x DBU/hour per band x capacity bands,
    where modeled users = ceil(concurrent users x scenario factor) and
    bands = ceil(modeled users / users per band).
    Historical values replace the formula only when concurrency is validated.
    """
    s, a = req.sql, req.assumptions
    if s is None:
        return []
    items = []
    for sc in req.scenarios:
        users = max(1, math.ceil(s.concurrent_users * a.sql_concurrency_factor[sc]))
        bands = max(1, math.ceil(users / a.sql_users_per_capacity_band))
        hist = _calibrated(calibration.sql_monthly_dbu if calibration else None,
                           calibration.sql_peers if calibration else 0, sc, a.min_calibration_peers)
        if hist is not None and calibration and calibration.ten_concurrent_users_validated is True:
            dbu, ev, basis = hist, Evidence.CONFIRMED, "HISTORICALLY_CALIBRATED_CONCURRENCY_VALIDATED"
            formula = f"calibrated {_fmt(hist)} DBU/month"
        else:
            hours = a.sql_active_hours_per_day[sc]
            dbu = hours * s.working_days_per_month * a.sql_dbu_per_hour_per_band * bands
            ev, basis = Evidence.PLANNING_ASSUMPTION, "CONCURRENCY_AWARE_PLANNING_DEFAULT"
            formula = (f"{_fmt(hours)} h/day x {s.working_days_per_month} days x {_fmt(a.sql_dbu_per_hour_per_band)} DBU/h"
                       f" x {bands} band(s) [{users} modeled users]")
        items.append(_price(sc, s.component_id, "SQL_REPORTING", f"{s.name} (SQL_PRO)", dbu, "DBU", "DATABRICKS",
                            "SQL_PRO", req.region, pricing, Recurrence.MONTHLY, ev, basis, formula,
                            ["SQL capacity bands are a planning assumption, not a SQL Pro capacity guarantee."]))
    return items


# ---- 6.3 Data transfer -------------------------------------------------------------------

def engine_data_transfer(req: EstimateRequest, pricing: PricingProvider) -> List[LineItem]:
    """AWS DataSync: recurring daily GB x transfer days, plus an optional one-time migration."""
    t = req.transfer
    if t is None:
        return []
    items = []
    for sc in req.scenarios:
        daily = _by_scenario(sc, t.daily_gb_low, t.daily_gb_expected, t.daily_gb_high)
        gb = None if daily is None else daily * t.transfer_days_per_month
        items.append(_price(sc, "TRANSFER-RECURRING", "DATA_TRANSFER", "Recurring AWS DataSync transfer", gb, "GB",
                            "AWS", "DataSync-Bytes", req.region, pricing, Recurrence.MONTHLY, Evidence.CONFIRMED,
                            "TEAM_SUPPLIED_DAILY_VOLUME",
                            "daily volume" if daily is None else f"{_fmt(daily)} GB/day x {t.transfer_days_per_month} days"))
        if t.initial_transfer_gb is not None:
            items.append(_price(sc, "TRANSFER-MIGRATION", "DATA_TRANSFER", "One-time migration via AWS DataSync",
                                t.initial_transfer_gb, "GB", "AWS", "DataSync-Bytes", req.region, pricing,
                                Recurrence.ONE_TIME, Evidence.CONFIRMED, "TEAM_SUPPLIED_MIGRATION_VOLUME",
                                "one-time migration volume"))
    return items


# ---- 6.4 AWS storage and encryption ------------------------------------------------------

def engine_aws_storage(req: EstimateRequest, pricing: PricingProvider) -> List[LineItem]:
    """S3 storage, S3 write and read requests, KMS keys, and KMS requests.

    Storage is the same in every scenario (retained volume is a team-supplied value).
    Read requests and decrypt-on-read stay PENDING until the read pattern is known.
    """
    s = req.storage
    if s is None:
        return []
    items = []
    req_ev = Evidence.CONFIRMED if s.request_assumptions_confirmed else Evidence.PLANNING_ASSUMPTION
    for sc in req.scenarios:
        gb = None if s.retained_tb is None else s.retained_tb * 1000.0
        items.append(_price(sc, "S3-STORAGE", "AWS_STORAGE", "S3 Standard retained storage", gb, "GB_MONTH", "AWS",
                            "TimedStorage-ByteHrs", req.region, pricing, Recurrence.MONTHLY, Evidence.CONFIRMED,
                            "TEAM_SUPPLIED_RETAINED_STORAGE", f"{s.retained_tb} TB x 1,000 GB"))
        files = None if s.files_per_day is None else s.files_per_day * s.days_per_month
        writes = None if files is None or s.s3_write_requests_per_file is None else files * s.s3_write_requests_per_file / 1000
        items.append(_price(sc, "S3-WRITE-REQUESTS", "AWS_STORAGE", "S3 write/list requests (Tier 1)", writes,
                            "REQUEST_1000", "AWS", "Requests-Tier1", req.region, pricing, Recurrence.MONTHLY, req_ev,
                            "FILES_X_WRITES_PER_FILE",
                            f"{s.files_per_day} files/day x {s.days_per_month} days x {s.s3_write_requests_per_file} write/file / 1,000"))
        if s.s3_read_requests_per_file is None:
            items.append(_pending(sc, "S3-READ-REQUESTS", "AWS_STORAGE", "S3 read requests (Tier 2)", "REQUEST_1000",
                                  Recurrence.MONTHLY, "READ_PATTERN_REQUIRED",
                                  "S3 read frequency not supplied; pending, not zero."))
        else:
            reads = None if files is None else files * s.s3_read_requests_per_file / 1000
            items.append(_price(sc, "S3-READ-REQUESTS", "AWS_STORAGE", "S3 read requests (Tier 2)", reads,
                                "REQUEST_1000", "AWS", "Requests-Tier2", req.region, pricing, Recurrence.MONTHLY,
                                req_ev, "FILES_X_READS_PER_FILE",
                                f"{s.files_per_day} files/day x {s.days_per_month} days x {s.s3_read_requests_per_file} reads/file / 1,000"))
        if s.kms_keys:
            items.append(_price(sc, "KMS-KEYS", "AWS_STORAGE", "KMS customer-managed keys", s.kms_keys, "KEY_MONTH",
                                "AWS", "KMS-Keys", req.region, pricing, Recurrence.MONTHLY, Evidence.CONFIRMED,
                                "TEAM_SUPPLIED_KEY_COUNT", "key count"))
        if s.encrypted_files_per_day:
            enc = s.encrypted_files_per_day * s.days_per_month
            kms_req = None if s.kms_requests_per_encrypted_file is None else enc * s.kms_requests_per_encrypted_file / 10000
            items.append(_price(sc, "KMS-ENCRYPT-REQUESTS", "AWS_STORAGE", "KMS encryption requests", kms_req,
                                "REQUEST_10000", "AWS", "KMS-Requests", req.region, pricing, Recurrence.MONTHLY,
                                req_ev, "ENCRYPTED_FILES_X_REQUESTS_PER_FILE",
                                f"{_fmt(s.encrypted_files_per_day)} files/day x {s.days_per_month} days x "
                                f"{s.kms_requests_per_encrypted_file} request/file / 10,000"))
            if s.s3_read_requests_per_file is None:
                items.append(_pending(sc, "KMS-DECRYPT-REQUESTS", "AWS_STORAGE", "KMS decrypt requests on read",
                                      "REQUEST_10000", Recurrence.MONTHLY, "READ_PATTERN_REQUIRED",
                                      "KMS decrypt-on-read depends on read frequency; pending, not zero."))
            else:
                dec = enc * s.s3_read_requests_per_file * (s.kms_requests_per_encrypted_file or 0) / 10000
                items.append(_price(sc, "KMS-DECRYPT-REQUESTS", "AWS_STORAGE", "KMS decrypt requests on read", dec,
                                    "REQUEST_10000", "AWS", "KMS-Requests", req.region, pricing, Recurrence.MONTHLY,
                                    req_ev, "ENCRYPTED_READS_X_REQUESTS", "encrypted reads / 10,000"))
    return items


# ---- 6.5 Model API (pay per token) -------------------------------------------------------

def _token_value(sc, low, expected, high):
    """Return (tokens, evidence, basis). Expected falls back to the midpoint of a supplied
    range and is labeled; it is never silently invented. STRESS uses HIGH."""
    if sc == "EXPECTED":
        if expected is not None:
            return float(expected), Evidence.CONFIRMED, "TEAM_SUPPLIED_EXPECTED"
        if low is not None and high is not None:
            return (low + high) / 2.0, Evidence.RANGE_DERIVED, "MIDPOINT_OF_SUPPLIED_RANGE"
        return None, Evidence.PLANNING_ASSUMPTION, "EXPECTED_TOKENS_REQUIRED"
    value = low if sc == "LOW" else high
    return (None if value is None else float(value)), Evidence.RANGE_DERIVED, ("SUPPLIED_LOW" if sc == "LOW" else "SUPPLIED_HIGH")


def price_tokens(scenario, component_id, description, model, serving_mode, input_tokens, output_tokens,
                 region, pricing: PricingProvider, recurrence, evidence, basis, cache_tokens: float = 0.0) -> LineItem:
    """tokens / 1,000,000 x model DBUs per 1M tokens = DBUs; DBUs x account USD/DBU = cost."""
    if serving_mode != "PAY_PER_TOKEN":
        return _pending(scenario, component_id, "MODEL_API", description, "DBU", recurrence, basis,
                        f"{serving_mode} is not priced by the token formula.")
    if input_tokens is None or output_tokens is None:
        return _pending(scenario, component_id, "MODEL_API", description, "DBU", recurrence, basis,
                        "Token quantity missing; output is never inferred from input.")
    conv, warn = pricing.get_model_conversion(model, serving_mode)
    if conv is None:
        return _pending(scenario, component_id, "MODEL_API", description, "DBU", recurrence, basis, warn)
    if conv.input_dbu_per_million is None or conv.output_dbu_per_million is None or (
            cache_tokens and conv.cache_dbu_per_million is None):
        return _pending(scenario, component_id, "MODEL_API", description, "DBU", recurrence, basis,
                        f"Conversion for {model} is incomplete.")
    dbu = (input_tokens / 1e6 * conv.input_dbu_per_million
           + output_tokens / 1e6 * conv.output_dbu_per_million
           + cache_tokens / 1e6 * (conv.cache_dbu_per_million or 0.0))
    prefix = (f"{model}: {_fmt(input_tokens)} input tokens x {_fmt(conv.input_dbu_per_million)} + "
              f"{_fmt(output_tokens)} output tokens x {_fmt(conv.output_dbu_per_million)} DBU per 1M")
    return _price(scenario, component_id, "MODEL_API", description, dbu, "DBU", "DATABRICKS", conv.account_sku,
                  region, pricing, recurrence, evidence, basis, prefix)


def engine_model_api(req: EstimateRequest, pricing: PricingProvider) -> List[LineItem]:
    """Recurring endpoint calls and one-time token jobs (for example, corpus indexing)."""
    a, items = req.assumptions, []
    for sc in req.scenarios:
        tsc = "HIGH" if sc == "STRESS" else sc
        for e in req.model_endpoints:
            calls = e.calls_per_day * (a.model_stress_call_multiplier if sc == "STRESS" else 1.0)
            it, iev, ib = _token_value(tsc, e.input_tokens_low, e.input_tokens_expected, e.input_tokens_high)
            ot, oev, ob = _token_value(tsc, e.output_tokens_low, e.output_tokens_expected, e.output_tokens_high)
            monthly_calls = calls * req.model_days_per_month
            weakest = Evidence.PLANNING_ASSUMPTION if Evidence.PLANNING_ASSUMPTION in (iev, oev) else (
                Evidence.RANGE_DERIVED if Evidence.RANGE_DERIVED in (iev, oev) else Evidence.CONFIRMED)
            items.append(price_tokens(
                sc, e.component_id, f"{e.role} ({e.model})", e.model, e.serving_mode,
                None if it is None else monthly_calls * it, None if ot is None else monthly_calls * ot,
                req.region, pricing, Recurrence.MONTHLY, weakest,
                f"input={ib}; output={ob}; {_fmt(calls)} calls/day x {req.model_days_per_month} days"))
        for j in req.one_time_model_jobs:
            it, _, ib = _token_value(tsc, j.input_tokens_low, None, j.input_tokens_high)
            ot, _, ob = _token_value(tsc, j.output_tokens_low, None, j.output_tokens_high)
            items.append(price_tokens(sc, j.component_id, f"{j.description} ({j.model})", j.model, j.serving_mode,
                                      it, ot, req.region, pricing, Recurrence.ONE_TIME,
                                      Evidence.RANGE_DERIVED, f"input={ib}; output={ob}"))
    return items


def compare_models(endpoint: ModelEndpoint, models: List[str], days_per_month: int = 30,
                   region: str = "US_EAST_1", pricing: Optional[PricingProvider] = None) -> List[Dict[str, Any]]:
    """Price the same call pattern on alternative models. Alternatives are mutually
    exclusive and must never be summed."""
    pricing = pricing or RegistryPricingProvider()
    rows = []
    for m in models:
        row: Dict[str, Any] = {"model": m}
        for sc in ("LOW", "EXPECTED", "HIGH"):
            it, _, _ = _token_value(sc, endpoint.input_tokens_low, endpoint.input_tokens_expected, endpoint.input_tokens_high)
            ot, _, _ = _token_value(sc, endpoint.output_tokens_low, endpoint.output_tokens_expected, endpoint.output_tokens_high)
            monthly = endpoint.calls_per_day * days_per_month
            li = price_tokens(sc, endpoint.component_id, endpoint.role, m, endpoint.serving_mode,
                              None if it is None else monthly * it, None if ot is None else monthly * ot,
                              region, pricing, Recurrence.MONTHLY, Evidence.RANGE_DERIVED, "COMPARISON")
            row[f"{sc.lower()}_usd"] = li.cost_usd
        row["status"] = "PRICED" if all(row[k] is not None for k in ("low_usd", "expected_usd", "high_usd")) else "PENDING"
        rows.append(row)
    return rows


# =============================================================================
# PART 7  ORCHESTRATION
# =============================================================================

def estimate(req: EstimateRequest, pricing: Optional[PricingProvider] = None,
             calibration: Optional[CalibrationData] = None) -> "EstimateResult":
    """THE single entry point. Validate, run every applicable engine, roll up totals.

    Same request + same pricing + same calibration -> same result.
    """
    validate_request(req)
    pricing = pricing or RegistryPricingProvider()
    calibration_ignored = calibration is not None and not req.calibration_allowed
    if not req.calibration_allowed:
        calibration = None

    processing_items, decisions = engine_data_processing(req, pricing, calibration)
    items = (processing_items
             + engine_sql(req, pricing, calibration)
             + engine_data_transfer(req, pricing)
             + engine_aws_storage(req, pricing)
             + engine_model_api(req, pricing))

    totals = {sc: _scenario_total(sc, [i for i in items if i.scenario == sc]) for sc in req.scenarios}
    ref = "EXPECTED" if "EXPECTED" in req.scenarios else req.scenarios[0]

    missing = sorted({f"{i.component_id}: {w}" for i in items if i.treatment == Treatment.PENDING for w in i.warnings})
    warnings = sorted({w for i in items if i.scenario == ref and i.treatment == Treatment.INCLUDED for w in i.warnings})
    if calibration_ignored:
        warnings.append("Historical calibration was supplied but ignored: this request is locked (calibration_allowed=False).")
    assumptions_used = sorted({f"{i.component_id} [{i.evidence}]: {i.basis}" for i in items
                               if i.scenario == ref and i.evidence != Evidence.CONFIRMED
                               and i.treatment == Treatment.INCLUDED})

    return EstimateResult(
        calculator_version=CALCULATOR_VERSION,
        use_case_id=req.use_case_id,
        use_case_name=req.use_case_name,
        generated_at=datetime.now(timezone.utc).isoformat(timespec="seconds"),
        scenarios=list(req.scenarios),
        line_items=items,
        totals=totals,
        compute_decisions=decisions,
        overall_confidence=_overall_confidence(items, req.scenarios),
        missing_inputs=missing,
        assumptions_used=assumptions_used,
        warnings=warnings,
        calibration_used=calibration is not None,
        scope_included=list(req.scope_included),
        scope_excluded=list(req.scope_excluded),
        notes=list(req.notes),
        metadata=dict(req.metadata),
    )


@dataclass
class ScenarioTotal:
    scenario: str
    recurring_monthly_usd: float
    annual_recurring_usd: float
    one_time_usd: float
    first_year_usd: float
    databricks_dbu_monthly: float
    databricks_monthly_usd: float
    aws_monthly_usd: float
    pending_recurring_items: int
    pending_one_time_items: int
    status: str


def _scenario_total(sc: str, items: List[LineItem]) -> ScenarioTotal:
    """Totals only ever add INCLUDED lines. PENDING lines are counted, never summed.

        recurring monthly = sum of included monthly lines
        annual recurring  = 12 x recurring monthly           (Year 2 onward)
        first year        = 12 x recurring monthly + one-time (one-time counted once)
    """
    inc = [i for i in items if i.treatment == Treatment.INCLUDED]
    rec = [i for i in inc if i.recurrence == Recurrence.MONTHLY]
    one = [i for i in inc if i.recurrence == Recurrence.ONE_TIME]
    monthly = sum(i.cost_usd for i in rec)
    one_time = sum(i.cost_usd for i in one)
    dbx = [i for i in rec if i.unit == "DBU"]
    dbx_usd = sum(i.cost_usd for i in dbx)
    pend_rec = sum(1 for i in items if i.treatment == Treatment.PENDING and i.recurrence == Recurrence.MONTHLY)
    pend_one = sum(1 for i in items if i.treatment == Treatment.PENDING and i.recurrence == Recurrence.ONE_TIME)
    return ScenarioTotal(sc, monthly, monthly * 12, one_time, monthly * 12 + one_time,
                         sum(i.quantity for i in dbx), dbx_usd, monthly - dbx_usd, pend_rec, pend_one,
                         "COMPLETE" if pend_rec + pend_one == 0 else "PARTIAL_PENDING_INPUTS")


def _overall_confidence(items: List[LineItem], scenarios: List[str]) -> Dict[str, Any]:
    """Confidence reflects how much of the reference-scenario recurring cost rests on
    planning assumptions. Rate quality does not raise it.

        planning-assumption share >= 50%           -> LOW
        planning + range-derived share >= 50%      -> MEDIUM
        otherwise                                  -> HIGH
    Any pending recurring item caps confidence at MEDIUM.
    """
    ref = "EXPECTED" if "EXPECTED" in scenarios else scenarios[0]
    rec = [i for i in items if i.scenario == ref and i.recurrence == Recurrence.MONTHLY]
    priced = [i for i in rec if i.treatment == Treatment.INCLUDED]
    total = sum(i.cost_usd for i in priced)
    if not total:
        return {"rating": "LOW", "reference_scenario": ref, "reason": "No recurring cost could be priced."}
    planning = sum(i.cost_usd for i in priced if i.evidence == Evidence.PLANNING_ASSUMPTION) / total
    ranged = sum(i.cost_usd for i in priced if i.evidence == Evidence.RANGE_DERIVED) / total
    rating = "LOW" if planning >= 0.5 else ("MEDIUM" if planning + ranged >= 0.5 else "HIGH")
    if rating == "HIGH" and any(i.treatment == Treatment.PENDING for i in rec):
        rating = "MEDIUM"
    return {"rating": rating, "reference_scenario": ref,
            "planning_assumption_share": round(planning, 4), "range_derived_share": round(ranged, 4),
            "reason": f"{planning:.0%} of {ref} recurring cost rests on planning assumptions; "
                      f"{ranged:.0%} on team-supplied ranges."}


# =============================================================================
# PART 8  OUTPUT
# =============================================================================

@dataclass
class EstimateResult:
    calculator_version: str
    use_case_id: str
    use_case_name: str
    generated_at: str
    scenarios: List[str]
    line_items: List[LineItem]
    totals: Dict[str, ScenarioTotal]
    compute_decisions: List[ComputeDecision]
    overall_confidence: Dict[str, Any]
    missing_inputs: List[str]
    assumptions_used: List[str]
    warnings: List[str]
    calibration_used: bool
    scope_included: List[str]
    scope_excluded: List[str]
    notes: List[str]
    metadata: Dict[str, Any]

    def to_dict(self) -> Dict[str, Any]:
        return asdict(self)

    def to_json(self, indent: int = 2) -> str:
        return json.dumps(self.to_dict(), indent=indent, default=str)

    def line_item_rows(self) -> List[Dict[str, Any]]:
        return [{**asdict(i), "warnings": "; ".join(i.warnings)} for i in self.line_items]

    def total_rows(self) -> List[Dict[str, Any]]:
        return [asdict(self.totals[s]) for s in self.scenarios]

    def decision_rows(self) -> List[Dict[str, Any]]:
        return [{**asdict(d), "eligible": ", ".join(d.eligible)} for d in self.compute_decisions]

    def cost_by_component(self, scenario: str, engines: Optional[Tuple[str, ...]] = None,
                          component_ids: Optional[Tuple[str, ...]] = None, recurrence: str = Recurrence.MONTHLY) -> float:
        """Sum of included cost for a filtered slice of one scenario."""
        return sum(i.cost_usd for i in self.line_items
                   if i.scenario == scenario and i.treatment == Treatment.INCLUDED and i.recurrence == recurrence
                   and (engines is None or i.engine in engines)
                   and (component_ids is None or i.component_id in component_ids))


def _money(v: Optional[float]) -> str:
    return "PENDING" if v is None else f"${v:,.2f}"


def format_summary(result: EstimateResult) -> str:
    """Plain-language summary suitable for an email, a deck note, or an agent reply."""
    t = result.totals
    ref = result.overall_confidence["reference_scenario"]
    lines = [f"DCP Smart Estimation Calculator v{result.calculator_version}",
             f"Use case: {result.use_case_id} | {result.use_case_name}", ""]
    lines.append("Recurring monthly planning range:")
    for sc in result.scenarios:
        tag = " (operating sensitivity, not a forecast)" if sc == "STRESS" else ""
        lines.append(f"  {sc:<9}{_money(t[sc].recurring_monthly_usd):>14}/month{tag}")
    if any(t[sc].one_time_usd or t[sc].pending_one_time_items for sc in result.scenarios):
        lines.append("One-time costs (separate from recurring):")
        for sc in result.scenarios:
            lines.append(f"  {sc:<9}{_money(t[sc].one_time_usd):>14}")
    lines += ["", f"First-year total ({ref}): {_money(t[ref].first_year_usd)} = 12 x recurring + one-time",
              f"Annual recurring, Year 2 onward ({ref}): {_money(t[ref].annual_recurring_usd)}",
              f"Overall confidence: {result.overall_confidence['rating']} - {result.overall_confidence['reason']}"]
    if result.missing_inputs:
        lines += ["", "Pending (not counted, not zero):"] + [f"  - {m}" for m in result.missing_inputs]
    if result.assumptions_used:
        lines += ["", f"Assumptions behind the {ref} figure:"] + [f"  - {a}" for a in result.assumptions_used]
    if result.warnings:
        lines += ["", "Notes:"] + [f"  - {w}" for w in result.warnings]
    if result.scope_included:
        lines += ["", "Included scope: " + "; ".join(result.scope_included)]
    if result.scope_excluded:
        lines += ["Excluded scope: " + "; ".join(result.scope_excluded)]
    lines += ["", "Internal planning estimate, not an invoice or committed run rate."]
    return "\n".join(lines)


# =============================================================================
# PART 9  PRESETS
# A preset only builds an EstimateRequest. It contains the team's inputs and nothing else.
# To add a preset: write a builder function and register it in PRESETS.
# =============================================================================

# Backfill intensity locked from the presented SEND estimate (deck slide 7), which used
# historical calibration of comparable batch jobs at the time:
#   Expected: 0.55 DBUs for one 3-hour run   High/Stress: 1.56 DBUs per 5-hour run
SEND_BACKFILL_DBU_PER_HOUR = {"LOW": 0.312, "EXPECTED": 0.55 / 3, "HIGH": 1.56 / 5, "STRESS": 1.56 / 5}
SEND_CONTINUOUS_DBU_PER_HOUR = {"LOW": 0.5, "EXPECTED": 1.0, "HIGH": 1.5, "STRESS": 2.0}


def preset_send_us01(retained_storage_tb: float = 10.0, files_per_day: float = 200,
                     encrypted_files_per_day: float = 40, kms_keys: float = 1,
                     migration_gb: float = 10000, s3_read_requests_per_file: Optional[float] = None,
                     scenarios: Optional[List[str]] = None) -> EstimateRequest:
    """SEND_US01 Reporting and Reconciliation (OZONE -> AWS S3 for Databricks).

    Locked to the compute assumptions SEND accepted on 1 Oct 2026, so it reproduces the
    presented figures on every run. Always exactly two processing components: one
    continuous streaming workload and one event-driven resiliency/backfill batch that runs
    1-5 hours when needed (frequency unconfirmed). Storage, file, and KMS values come from
    SEND's 1 Oct 2026 follow-up.
    """
    return EstimateRequest(
        use_case_id="SEND_US01",
        use_case_name="Reporting and Reconciliation",
        scenarios=scenarios or list(SCENARIOS_ALL),
        calibration_allowed=False,
        processing=[
            ProcessingComponent("SEND_US01-C01", "Continuous streaming data processing", "CONTINUOUS_STREAMING",
                                pattern="CONTINUOUS",
                                dbu_per_hour=dict(SEND_CONTINUOUS_DBU_PER_HOUR),
                                dbu_per_hour_basis="PRESENTED_PLANNING_INTENSITY",
                                dbu_per_hour_evidence=Evidence.PLANNING_ASSUMPTION,
                                evidence="One continuously running workload supporting Bronze, Silver, and Gold."),
            ProcessingComponent("SEND_US01-C02", "Event-driven batch resiliency and backfill", "EVENT_DRIVEN_BATCH",
                                pattern="AS_NEEDED", runtime_hours_low=1, runtime_hours_expected=3,
                                runtime_hours_high=5,
                                dbu_per_hour=dict(SEND_BACKFILL_DBU_PER_HOUR),
                                dbu_per_hour_basis="LOCKED_FROM_PRESENTED_HISTORICAL_CALIBRATION",
                                dbu_per_hour_evidence=Evidence.CONFIRMED,
                                evidence="Runs 1 to 5 hours when backfill is needed; frequency unconfirmed."),
        ],
        sql=SqlReporting("SEND_US01-SQL", "Daily and on-demand reporting", concurrent_users=10,
                         working_days_per_month=22, total_users=50),
        transfer=DataTransfer(daily_gb_low=6, daily_gb_expected=8, daily_gb_high=10, transfer_days_per_month=22,
                              initial_transfer_gb=migration_gb,
                              evidence="6-8 GB/day today, 10 GB/day upper planning value next year."),
        storage=AwsStorage(retained_tb=retained_storage_tb, files_per_day=files_per_day,
                           encrypted_files_per_day=encrypted_files_per_day, kms_keys=kms_keys, days_per_month=30,
                           s3_write_requests_per_file=1, s3_read_requests_per_file=s3_read_requests_per_file,
                           kms_requests_per_encrypted_file=1, request_assumptions_confirmed=False,
                           evidence="SEND supplied 8-10 TB retained, 200 files/day, 40 encrypted files/day, 1 KMS key."),
        scope_included=["Databricks processing and SQL", "AWS DataSync", "S3 storage and requests", "KMS"],
        scope_excluded=["Non-production environments", "AXON/MSK allocation", "Replacement processing service"],
        notes=["1 S3 write request per file and 1 KMS request per encrypted file are assumptions."],
        metadata={"source": "SEND intake and 1 Oct 2026 follow-up",
                  "reference_values": {
                      # Core = processing + SQL + recurring DataSync, from deck slide 7.
                      "core_monthly_usd": {"LOW": 146.76, "EXPECTED": 292.60, "HIGH": 531.78, "STRESS": 808.95},
                      # All-in monthly at 10 TB, from deck slide 10.
                      "high_all_in_monthly_usd": 762.81,
                      "high_first_year_usd": 9278.76}},
    )


def preset_ai_rag_model_api() -> EstimateRequest:
    """MD AI Assistant RAG (Developer Experience). Databricks model inference and
    embeddings only; retrieval, vector search, and application compute run on premises."""
    return EstimateRequest(
        use_case_id="AI_RAG_MODEL_API",
        use_case_name="MD AI Assistant RAG",
        scenarios=["LOW", "EXPECTED", "HIGH"],
        model_days_per_month=30,
        model_endpoints=[
            ModelEndpoint("MD-AI-C01", "gpt-5.4-nano", "Router, rerank, answerability", 330, 500, None, 10000, 50, None, 300),
            ModelEndpoint("MD-AI-C02", "gte-large-en", "Query and incremental chunk embeddings", 300, 50, None, 600, 0, 0, 0),
            ModelEndpoint("MD-AI-C03", "gpt-5-4", "Indexing enrichment", 215, 1000, None, 4000, 100, None, 2000),
            ModelEndpoint("MD-AI-C04", "claude-sonnet-4-6", "Final answer", 132, 5000, None, 40000, 300, None, 1500),
        ],
        one_time_model_jobs=[
            OneTimeModelJob("MD-AI-OT-GPT", "gpt-5-4", "Full-corpus indexing enrichment",
                            70_000_000, 75_000_000, 22_000_000, 24_000_000, api_calls=42_600),
            OneTimeModelJob("MD-AI-OT-EMBED", "gte-large-en", "Full-corpus embeddings",
                            33_000_000, 33_000_000, 0, 0, api_calls=15_000),
        ],
        scope_included=["Databricks model inference", "Embedding generation"],
        scope_excluded=["On-premises indexing orchestration", "Retrieval", "Vector storage and search",
                        "Application compute", "General storage"],
        notes=["990 endpoint calls/day stated; 977 allocated; 13/day unallocated and not assigned.",
               "Expected tokens are midpoints of the supplied ranges until first-run actuals exist."],
        metadata={"owner": "Marco Rocco", "product": "Developer Experience (Mastercard Developer)",
                  "stated_calls_per_day": 990,
                  "final_answer_alternatives": ["claude-sonnet-4-6", "gpt-5-4", "gpt-5.4-nano"]},
    )


def new_workload_template() -> Dict[str, Any]:
    """Blank request for a new workload. Fill in, delete unused sections, then
    EstimateRequest.from_dict(...). Keys starting with '_' are comments and are ignored."""
    return {
        "_how_to_use": "Fill in values. Use null for unknown values (they stay PENDING). Delete sections you do not need.",
        "use_case_id": "NEW_WORKLOAD_01",
        "use_case_name": "Describe the workload",
        "scenarios": ["LOW", "EXPECTED", "HIGH"],
        "region": "US_EAST_1",
        "processing": [{
            "_workload_types": list(WORKLOAD_TYPES),
            "component_id": "NEW-C01", "name": "Daily batch ingestion", "workload_type": "SCHEDULED_BATCH",
            "pattern": "SCHEDULED", "runtime_hours_low": 0.5, "runtime_hours_expected": 1.0,
            "runtime_hours_high": 2.0, "runs_per_month": 30, "evidence": "Who supplied these values"}],
        "sql": {"component_id": "NEW-SQL", "name": "Dashboards", "concurrent_users": 5, "working_days_per_month": 22},
        "transfer": {"daily_gb_low": 1, "daily_gb_expected": 2, "daily_gb_high": 4, "transfer_days_per_month": 22,
                     "initial_transfer_gb": None},
        "storage": {"retained_tb": 1.0, "files_per_day": 50, "encrypted_files_per_day": 0, "kms_keys": 0,
                    "days_per_month": 30, "s3_write_requests_per_file": 1, "s3_read_requests_per_file": None},
        "model_endpoints": [],
        "one_time_model_jobs": [],
        "assumptions": {"_note": "Optional overrides of PlanningAssumptions, e.g. {\"batch_dbu_per_hour\": 2.0}"},
        "scope_included": [], "scope_excluded": [], "notes": [],
    }


PRESETS = {
    "SEND_US01": (preset_send_us01, "Streaming + backfill batch + SQL + DataSync + S3/KMS (locked to presented estimate)"),
    "AI_RAG_MODEL_API": (preset_ai_rag_model_api, "Pay-per-token model inference and embeddings"),
}


def list_presets() -> Dict[str, str]:
    return {k: v[1] for k, v in PRESETS.items()}


def load_preset(name: str, **overrides) -> EstimateRequest:
    if name not in PRESETS:
        raise ValueError(f"Unknown preset {name!r}. Available: {sorted(PRESETS)}")
    return PRESETS[name][0](**overrides)


# =============================================================================
# PART 10  OPTIONAL DATABRICKS HELPERS (require Spark; imported lazily)
# =============================================================================

class DatabricksAccountRateOverlay:
    """Use an exact, currently active row from system.billing.account_prices when exactly
    one distinct price exists; otherwise defer to the base provider (the registry).

    Exact-match rules (same as the registry):
      * provider DATABRICKS and unit DBU only; AWS lookups always go to the base provider
      * region must equal the overlay's region (the account and workspace region);
        any other region defers to the base provider, which fails closed
      * the row must be in effect now (price_start_time <= now < price_end_time)
      * cloud AWS, currency USD, and usage unit DBU when those columns exist
    rate_column is the one price column read. It is not guessed: confirm which column
    holds the account rate (for example $0.3465 for Jobs Serverless) with compare_to_registry().
    """

    def __init__(self, spark, base: Optional[PricingProvider] = None, region: str = "US_EAST_1",
                 rate_column: str = "pricing.default"):
        self.spark, self.base = spark, base or RegistryPricingProvider()
        self.region = region.upper()
        self.rate_column = rate_column
        self._cache: Dict[str, Optional[float]] = {}

    def _lookup(self, sku: str) -> Optional[float]:
        if sku in self._cache:
            return self._cache[sku]
        value = None
        try:
            from pyspark.sql import functions as F
            ap = self.spark.table("system.billing.account_prices")
            q = ap.where(F.upper(F.col("sku_name")) == sku.upper())
            if "price_start_time" in ap.columns:
                q = q.where(F.col("price_start_time") <= F.current_timestamp())
            if "price_end_time" in ap.columns:
                q = q.where(F.col("price_end_time").isNull() | (F.col("price_end_time") > F.current_timestamp()))
            for col_name, expected in (("cloud", "AWS"), ("currency_code", "USD"), ("usage_unit", "DBU")):
                if col_name in ap.columns:
                    q = q.where(F.upper(F.col(col_name)) == expected)
            for col in (self.rate_column,):
                try:
                    vals = [r[0] for r in q.select(F.col(col).cast("double")).where(F.col(col).isNotNull()).distinct().collect()]
                    if len(vals) == 1:
                        value = float(vals[0])
                        break
                except Exception:
                    continue
        except Exception:
            value = None
        self._cache[sku] = value
        return value

    def get_rate(self, provider, sku, unit, region) -> RateQuote:
        if provider.upper() == "DATABRICKS" and unit.upper() == "DBU" and region.upper() == self.region:
            live = self._lookup(sku)
            if live is not None:
                base = self.base.get_rate(provider, sku, unit, region)
                warning = None
                if base.usable and abs(base.rate - live) > 1e-9:
                    warning = (f"Live account rate for {sku} (${live:g}/DBU) differs from the approved "
                               f"rate list (${base.rate:g}/DBU); results will not match presented figures.")
                return RateQuote(live, RateStatus.GOVERNED,
                                 f"system.billing.account_prices (live, {self.rate_column})", warning)
        return self.base.get_rate(provider, sku, unit, region)

    def compare_to_registry(self) -> List[Dict[str, Any]]:
        """One row per Databricks DBU rate in the approved list: approved vs live. Use it to
        confirm rate_column holds the account rate before relying on live rates."""
        base = self.base if isinstance(self.base, RegistryPricingProvider) else RegistryPricingProvider()
        rows = []
        for r in base.rates:
            if r.provider == "DATABRICKS" and r.unit == "DBU" and r.region.upper() == self.region:
                live = self._lookup(r.sku)
                rows.append({"sku": r.sku, "approved_rate": r.rate, "approved_status": r.status,
                             "live_rate": live, "live_column": self.rate_column,
                             "result": ("NO SINGLE LIVE ROW" if live is None else
                                        "MATCH" if r.rate is not None and abs(r.rate - live) < 1e-9 else "DIFFERS")})
        return rows

    def get_model_conversion(self, model, serving_mode):
        return self.base.get_model_conversion(model, serving_mode)


def _percentiles(values) -> Tuple[Optional[float], Optional[float], Optional[float]]:
    a = sorted(float(x) for x in values if x is not None and math.isfinite(float(x)))
    if not a:
        return (None, None, None)

    def q(p):
        z = (len(a) - 1) * p
        i, j = math.floor(z), math.ceil(z)
        return a[i] if i == j else a[i] + (a[j] - a[i]) * (z - i)
    return (q(.25), q(.5), q(.75))


def calibrate_from_system_tables(spark, workspace_id: str, lookback_days: int = 90) -> CalibrationData:
    """Read-only calibration from system.billing.usage and system.query.history.

    Continuous peers: jobs running >= 60 days and >= 18 hours/day (monthly DBU).
    Batch peers:      jobs running <= 10 days and <= 10 hours/day (DBU per hour).
    SQL peers:        SQL Pro warehouses (monthly DBU).
    Results depend on the 90-day window, so they change over time. Lock values in a
    preset (dbu_per_hour) once an estimate has been presented.
    """
    from pyspark.sql import functions as F
    from pyspark.sql.window import Window

    out = CalibrationData(source=f"system.billing.usage workspace {workspace_id}, {lookback_days} days")
    u = (spark.table("system.billing.usage")
         .where(F.col("workspace_id").cast("string") == workspace_id)
         .where(F.col("usage_start_time") >= F.date_sub(F.current_timestamp(), lookback_days))
         .select("usage_start_time", "usage_end_time", F.col("usage_quantity").cast("double").alias("dbu"),
                 F.upper("sku_name").alias("sku"),
                 F.coalesce(F.col("usage_metadata.job_id").cast("string"),
                            F.col("usage_metadata.cluster_id").cast("string")).alias("resource"),
                 F.col("usage_metadata.warehouse_id").cast("string").alias("warehouse")))
    jobs = (u.where(F.col("sku").contains("JOBS") & F.col("resource").isNotNull()).groupBy("resource")
            .agg(F.sum("dbu").alias("dbu"), F.countDistinct(F.to_date("usage_start_time")).alias("days"),
                 F.sum((F.unix_timestamp("usage_end_time") - F.unix_timestamp("usage_start_time")) / 3600).alias("hours"))
            .withColumn("hpd", F.col("hours") / F.greatest("days", F.lit(1))))
    cont = [r[0] for r in jobs.where((F.col("days") >= 60) & (F.col("hpd") >= 18))
            .select(F.col("dbu") * 30 / lookback_days).collect()]
    batch = [r[0] for r in jobs.where((F.col("days") <= 10) & (F.col("hpd") <= 10) & (F.col("hours") > 0))
             .select(F.col("dbu") / F.col("hours")).collect()]
    sql = [r[0] for r in u.where(F.col("sku").contains("SQL") & F.col("sku").contains("PRO") & F.col("warehouse").isNotNull())
           .groupBy("warehouse").agg((F.sum("dbu") * 30 / lookback_days).alias("m")).select("m").collect()]
    out.continuous_peers, out.continuous_monthly_dbu = len(cont), _percentiles(cont)
    out.batch_peers, out.batch_dbu_per_hour = len(batch), _percentiles(batch)
    out.sql_peers, out.sql_monthly_dbu = len(sql), _percentiles(sql)
    try:
        q = (spark.table("system.query.history").where(F.col("workspace_id").cast("string") == workspace_id)
             .where(F.col("start_time") >= F.date_sub(F.current_timestamp(), lookback_days))
             .where(F.col("end_time").isNotNull()))
        ev = (q.select(F.col("start_time").alias("t"), F.lit(1).alias("d"))
              .unionByName(q.select(F.col("end_time").alias("t"), F.lit(-1).alias("d")))
              .groupBy("t").agg(F.sum("d").alias("d")))
        w = Window.orderBy("t").rowsBetween(Window.unboundedPreceding, 0)
        out.peak_concurrent_statements = ev.withColumn("a", F.sum("d").over(w)).agg(F.max("a")).first()[0]
        if "executed_by" in q.columns:
            peak_users = q.groupBy("start_time").agg(F.countDistinct("executed_by").alias("u")).agg(F.max("u")).first()[0]
            out.ten_concurrent_users_validated = (peak_users or 0) >= 10
    except Exception:
        out.source += " | concurrency unavailable"
    return out

'''
DCP_SOURCE_1 = r'''
"""Exact AWS billing-reference lookup; source period dates retained for audit only."""
import json

MAPPINGS = [
 ('DATASYNC','DataSync-Bytes','GB','AWS DataSync','USE1-Transferred-Bytes',None,'Data copied (per GB)','per GB',1),
 ('S3','TimedStorage-ByteHrs','GB_MONTH','Amazon Simple Storage Service','TimedStorage-ByteHrs','Standard','Storage','per GB-month',1),
 ('S3','Requests-Tier1','REQUEST_1000','Amazon Simple Storage Service','Requests-Tier1','Standard','Write requests (PUT, COPY, POST, LIST)','per 1,000 requests',1),
 ('S3','Requests-Tier2','REQUEST_1000','Amazon Simple Storage Service','Requests-Tier2','Standard','Read requests (GET, SELECT, all other)','per 1,000 requests',1),
 ('KMS','KMS-Requests','REQUEST_10000','AWS Key Management Service','us-east-1-KMS-Requests',None,'KMS API requests (encrypt, decrypt, generate data key)','per 1,000 requests',10),
 ('KMS','KMS-Keys','KEY_MONTH','AWS Key Management Service','us-east-1-KMS-Keys',None,'KMS key storage','per key-month',1),
]

def confirmed_datasync_unit(row, mapping):
    """User-confirmed link: this exact DataSync charge is per GB."""
    return (mapping == MAPPINGS[0] and row.get('service_name') == mapping[3]
            and row.get('region') == 'us-east-1' and row.get('usage_type') == mapping[4]
            and row.get('charge_type') == 'Data copied (per GB)'
            and row.get('price_unit') == 'per unit (unit not reported)')

def matching_rows(rows, mapping):
    service,sku,unit,name,usage,storage,charge,price_unit,factor=mapping
    return [r for r in rows if r['service_name']==name and r['region']=='us-east-1'
            and r['usage_type']==usage and r.get('s3_storage_class')==storage and r['charge_type']==charge]

def usable_row(row, mapping, basis):
    rate=row.get('billed_rate' if basis=='BILLED' else 'list_price')
    return ((row.get('price_unit')==mapping[7] or confirmed_datasync_unit(row,mapping))
            and rate is not None and rate>=0
            and (row.get('rate_status') or '').startswith('REFERENCE_ONLY'))

def row_order(row, basis):
    # Same ordering as SQL: independent of input ordering and source periods.
    number=lambda key: row[key] if row.get(key) is not None else -1
    return (row.get('source_row_id') or '', row.get('price_unit') or '',
            number('billed_rate' if basis=='BILLED' else 'list_price'),
            number('list_price'), number('billed_rate'), row.get('rate_status') or '')

def choose_row(rows, mapping, basis):
    if basis not in ('BILLED','LIST'): raise ValueError('basis must be BILLED or LIST')
    usable=[r for r in matching_rows(rows,mapping) if usable_row(r,mapping,basis)]
    return min(usable,key=lambda row:row_order(row,basis)) if usable else None

def select_rate(rows, mapping, as_of=None, basis='BILLED'):
    """Compatibility as_of is ignored. Select one usable row deterministically."""
    row=choose_row(rows,mapping,basis)
    return row['billed_rate' if basis=='BILLED' else 'list_price']*mapping[-1] if row is not None else None

def apply_aws_rates(request, rates):
    """Select exact AWS records without filtering source dates before constructing the pricing provider."""
    if 'aws_rows' not in rates:
        return rates
    meta=request.get('_aws_pricing') or {}
    if not isinstance(meta,dict): raise ValueError('_aws_pricing must be an object')
    as_of=rates['as_of']  # AWS request as_of is ignored; preserve Databricks pricing date.
    basis=str(meta.get('basis','BILLED')).upper()
    if basis not in ('BILLED','LIST'): raise ValueError('AWS basis must be BILLED or LIST')
    result=dict(rates,as_of=as_of,rows=[x for x in rates['rows'] if x['provider']!='AWS'])
    for mapping in MAPPINGS:
        service,sku,unit,name,usage,storage,charge,price_unit,factor=mapping
        candidates=matching_rows(rates['aws_rows'],mapping)
        chosen=choose_row(candidates,mapping,basis)
        value=chosen['billed_rate' if basis=='BILLED' else 'list_price']*factor if chosen is not None else None
        source=[{k:x.get(k) for k in ('source_row_id','period_start','period_end','price_unit','list_price','billed_rate','rate_status')} for x in ([chosen] if chosen is not None else [])]
        result['rows'].append(dict(provider='AWS',service=service,sku=sku,unit=unit,region='US_EAST_1',rate=value,status='REFERENCE_ONLY' if value is not None else 'PENDING',source='aws_pricing_list; basis='+basis+'; row='+(chosen.get('source_row_id') or 'UNIDENTIFIED' if chosen is not None else 'NONE'),effective_start=as_of,effective_end=None,observed_rate=None,notes=json.dumps(dict(basis=basis,period_validation_applied=False,unit_factor=factor,match_count=len(candidates),usable_match_count=sum(usable_row(x,mapping,basis) for x in candidates),selection_rule='first usable row ordered by source_row_id, price_unit, selected_rate, list_price, billed_rate, rate_status',unit_confirmation="User confirmed Data copied (per GB) is priced per GB" if chosen is not None and confirmed_datasync_unit(chosen,mapping) else None,source_rows=source))))
    result['source']=rates.get('source','')+'; aws_pricing_list; basis='+basis+'; as_of='+as_of
    return result

'''
DCP_SOURCE_2 = r'''
"""Thin adapter between the DCP calculator (notebooks/dcp_estimator.py) and Unity Catalog / Genie.

It does no math. It only:
  * builds the EstimateRequest: a preset ({"preset": "SEND_US01", "preset_args": {...}}) or a plain request JSON,
  * applies what-if overrides: preset keyword arguments (e.g. {"migration_gb": 8000}) and/or dotted paths on the
    request (e.g. {"transfer.daily_gb_high": -1}, {"processing[C02].runs_per_month": 4}),
  * builds the calculator's RegistryPricingProvider from dcp_rate_card (Databricks) and dated aws_pricing_list rows,
  * calls estimate() and returns result.to_dict() reshaped into lists for SQL, plus format_summary().
Validation errors (ValueError) come back as status REJECTED with the calculator's own messages.
"""
import json
from dataclasses import MISSING
from aws_pricing import apply_aws_rates

DISCLAIMER = "Internal planning estimate, not an invoice or committed run rate."
# "Core monthly" in the DCP output format: Databricks processing + SQL + recurring DataSync (no S3/KMS, no model API)
CORE_ENGINES = ("DATA_PROCESSING", "SQL_REPORTING", "DATA_TRANSFER")


def _apply_paths(d, paths):
    for path, val in paths.items():
        head, _, field = path.rpartition(".")
        if not head:
            d[field] = val
        elif head.startswith("processing[") and head.endswith("]"):
            cid = head[len("processing["):-1]
            hits = [c for c in d.get("processing") or [] if c.get("component_id") == cid or str(c.get("component_id", "")).endswith("-" + cid)]
            if not hits:
                raise ValueError(f"Override {path}: no processing component {cid!r}.")
            for c in hits:
                c[field] = val
        else:
            if d.get(head) is None:
                d[head] = {}
            if not isinstance(d[head], dict):
                raise ValueError(f"Override {path}: {head} is not an object.")
            d[head][field] = val
    return d


# Baseline quantities are planning assumptions, not observations. Explicit nulls,
# invalid values, model/workload choices and scope are deliberately never filled.
REQUIRED_DEFAULTS = {
    "processing": {"runtime_hours_low": 1, "runtime_hours_expected": 2,
                   "runtime_hours_high": 3, "runs_per_month": 30},
    "sql": {"concurrent_users": 10},
    "transfer": {"daily_gb_low": 5, "daily_gb_expected": 10, "daily_gb_high": 15},
    "storage": {"retained_tb": 2, "files_per_day": 100, "s3_read_requests_per_file": 1},
    "model_endpoints": {"calls_per_day": 100, "input_tokens_low": 500,
                        "input_tokens_expected": 1000, "input_tokens_high": 1500,
                        "output_tokens_low": 100, "output_tokens_expected": 200, "output_tokens_high": 300},
    "one_time_model_jobs": {"input_tokens_low": 500, "input_tokens_high": 1500,
                            "output_tokens_low": 100, "output_tokens_high": 300},
}
IDENTITY_DEFAULTS = {"processing": "Processing", "sql": "SQL",
                     "model_endpoints": "Model", "one_time_model_jobs": "ModelJob"}


def expand_model_planning(m, request):
    """Expand an explicit, versioned reference scenario; never change pricing math.

    Daily API calls are a TOTAL across reference roles, not user requests.
    The model/corpus choices are hypothetical, never measured workload facts.
    """
    d = json.loads(json.dumps(request))
    if not isinstance(d, dict) or "_model_planning" not in d:
        return d, []
    plan = d["_model_planning"]
    if d.get("_first_estimate") is not True or "preset" in d:
        raise ValueError("Model planning requires _first_estimate=true and cannot wrap a preset.")
    if not isinstance(plan, dict) or plan.get("profile") != "RAG_REFERENCE_V1":
        raise ValueError("Unknown model planning profile; use RAG_REFERENCE_V1.")
    if set(plan) - {"profile", "api_calls_per_day", "include_initial_indexing"}:
        raise ValueError("Unsupported model planning fields.")
    calls = plan.get("api_calls_per_day")
    import math
    if isinstance(calls, bool) or not isinstance(calls, (int, float)) or not math.isfinite(calls) or calls < 0:
        raise ValueError("api_calls_per_day must be a finite non-negative number.")
    indexing = plan.get("include_initial_indexing", False)
    if not isinstance(indexing, bool):
        raise ValueError("include_initial_indexing must be true or false.")
    if d.get("model_endpoints") or d.get("one_time_model_jobs"):
        raise ValueError("Do not combine a reference model scenario with supplied model components; use explicit components instead.")
    states = d.get("_areas") or {}
    if not isinstance(states, dict):
        raise ValueError("_areas must be an object.")
    for area in (["model_endpoints", "one_time_model_jobs"] if indexing else ["model_endpoints"]):
        if states.get(area) in ("EXCLUDED", "NOT_APPLICABLE"):
            raise ValueError("Reference planning conflicts with explicit scope for " + area)
    reference = m.preset_ai_rag_model_api().to_dict()
    endpoints = reference["model_endpoints"]
    reference_calls = sum(item["calls_per_day"] for item in endpoints)
    # Normalize the source role allocation to the supplied total model API calls.
    for item in endpoints:
        item["calls_per_day"] = calls * item["calls_per_day"] / reference_calls
    allocation = "reference weights 330:300:215:132 normalized from 977 total API calls; recurring query embeddings/enrichment are separate from initial full-corpus indexing"
    for item in endpoints:
        item.pop("component_id", None)
    d["model_endpoints"] = endpoints
    if indexing:
        d["one_time_model_jobs"] = reference["one_time_model_jobs"]
        for item in d["one_time_model_jobs"]:
            item.pop("component_id", None)
    audit = [{"field": "_model_planning.profile", "value": {
        "profile": plan["profile"], "basis": "hypothetical source-calculator RAG reference, not measured production usage",
        "api_calls_per_day_total": calls,
        "allocation": allocation,
        "models_and_tokens": endpoints,
        "initial_indexing": d.get("one_time_model_jobs", []),
        "indexing_basis": "independent hypothetical full-corpus tokens; never derived from daily calls" if indexing else "not estimated"
    }, "affects_cost": True}]
    return d, audit


def prepare_defaults(m, request):
    """Return a copy and an audit trail. Only omitted fields are defaultable.

    Apply documented quantity baselines to omitted fields only. Scope is never defaulted.
    Generated identifiers avoid every supplied identifier across all engines.
    """
    d, applied = expand_model_planning(m, request)
    if not isinstance(d, dict) or "preset" in d:
        return d, applied
    def put(obj, key, value, path, quantity=True):
        if key not in obj or (not quantity and (obj[key] is None or isinstance(obj[key], str) and not obj[key].strip())):
            obj[key] = value
            applied.append({"field": path + key, "value": value, "affects_cost": quantity})
    if d.get("_first_estimate") is True:
        put(d, "scenarios", list(m.SCENARIOS_ALL), "", False)
        # Unknown scope is retained, never silently changed to not applicable.
        raw = d.get("_areas")
        if raw is None:
            raw = d["_areas"] = {}
        if isinstance(raw, dict):
            for area in AREAS:
                if area not in raw and not _has(d.get(area)):
                    raw[area] = "UNKNOWN"
    put(d, "use_case_id", "ADHOC", "", False)
    put(d, "use_case_name", "New workload", "", False)
    used = set()
    for area, _, many in SECTIONS:
        values = d.get(area)
        for item in (values if isinstance(values, list) else [values]):
            if isinstance(item, dict) and isinstance(item.get("component_id"), str):
                used.add(item["component_id"])
    for area, cls, many in SECTIONS:
        values = d.get(area)
        if values is None:
            continue
        items = values if many and isinstance(values, list) else [values] if not many and isinstance(values, dict) else []
        for index, item in enumerate(items):
            if not isinstance(item, dict):
                continue
            path = f"{area}[{index}]." if many else area + "."
            if area in IDENTITY_DEFAULTS:
                prefix = IDENTITY_DEFAULTS[area]
                number = index + 1
                while f"{prefix.upper()}-{number:02d}" in used:
                    number += 1
                put(item, "component_id", f"{prefix.upper()}-{number:02d}", path, False)
                if isinstance(item.get("component_id"), str):
                    used.add(item["component_id"])
                label = "role" if area == "model_endpoints" else "description" if area == "one_time_model_jobs" else "name"
                put(item, label, f"{prefix} {index + 1}", path, False)
            # Read non-null numeric defaults from the source dataclass first.
            # None denotes an unknown in the core, not a usable planning quantity.
            core_fields = {f.name: f for f in m.fields(getattr(m, cls))}
            for field, definition in core_fields.items():
                value = definition.default
                if isinstance(value, (int, float)) and not isinstance(value, bool):
                    put(item, field, value, path)
            original = dict(item)
            defaults = REQUIRED_DEFAULTS[area]
            for field, value in defaults.items():
                if area == "processing":
                    workload = item.get("workload_type")
                    if workload not in m.WORKLOAD_TYPES or workload == "CONTINUOUS_STREAMING":
                        continue
                    if field == "runs_per_month" and workload == "EVENT_DRIVEN_BATCH":
                        continue  # preserve the core's existing event-driven scenario defaults
                if area == "model_endpoints" and field.endswith("_expected"):
                    base = field.removesuffix("_expected")
                    if original.get(base + "_low") is not None and original.get(base + "_high") is not None:
                        continue  # retain the core's midpoint-of-supplied-token-range behavior
                definition = core_fields[field]
                if definition.default is not MISSING and definition.default is not None:
                    value = definition.default
                # Explicit unknowns and supplied scenario values remain unchanged.
                put(item, field, value, path)
    if d.get("model_endpoints"):
        put(d, "model_days_per_month", m.EstimateRequest.__dataclass_fields__["model_days_per_month"].default, "")
    # Engine planning defaults stay in PlanningAssumptions, so source upgrades and
    # user assumption overrides continue to govern calculation without duplication.
    assumptions = d.get("assumptions") or {}
    if isinstance(assumptions, dict):
        core = m.PlanningAssumptions()
        keys = set()
        scenarios = d.get("scenarios") or ["LOW", "EXPECTED", "HIGH"]
        for item in d.get("processing") or []:
            if not isinstance(item, dict):
                continue
            streaming = item.get("workload_type") == "CONTINUOUS_STREAMING"
            if streaming:
                keys.add("continuous_hours_per_month")
            fixed = item.get("dbu_per_hour")
            if not isinstance(fixed, dict) or any(sc not in fixed for sc in scenarios):
                keys.add("continuous_dbu_per_hour" if streaming else "batch_dbu_per_hour")
            if item.get("workload_type") == "EVENT_DRIVEN_BATCH" and item.get("runs_per_month") is None:
                keys.add("unconfirmed_event_runs_per_month")
        if d.get("sql") is not None:
            keys.update(("sql_active_hours_per_day", "sql_concurrency_factor", "sql_dbu_per_hour_per_band", "sql_users_per_capacity_band"))
        if d.get("model_endpoints") and "STRESS" in scenarios:
            keys.add("model_stress_call_multiplier")
        for key in sorted(keys):
            if key not in assumptions:
                applied.append({"field": "assumptions." + key, "value": getattr(core, key), "affects_cost": True})
    return d, applied


def build_request(m, request, overrides=None):
    overrides = dict(overrides or {})
    paths = {k: v for k, v in overrides.items() if "." in k or "[" in k}
    kwargs = {k: v for k, v in overrides.items() if k not in paths}
    if "preset" in request:
        args = {**(request.get("preset_args") or {}), **kwargs}
        req = m.load_preset(request["preset"], **args)
        if not paths:
            return req
        d = req.to_dict()
    else:
        if kwargs:
            paths.update(kwargs)
        d = json.loads(json.dumps(request))
    return m.EstimateRequest.from_dict(prepare_defaults(m, _apply_paths(d, paths))[0])


def build_pricing(m, rates):
    """rates = {"as_of": "YYYY-MM-DD", "source": ..., "rows": [RateRecord fields...]}. Only these rows are used."""
    fields = {"provider", "service", "sku", "unit", "region", "rate", "status", "source",
              "effective_start", "effective_end", "observed_rate", "notes"}
    records = []
    for r in (rates or {}).get("rows") or []:
        rec = {k: r.get(k) for k in fields if r.get(k) is not None or k in ("rate", "effective_end", "observed_rate")}
        rec.setdefault("notes", "")
        rec.setdefault("effective_start", "2026-01-01")
        records.append(m.RateRecord(**rec))
    as_of = (rates or {}).get("as_of") or m.DEFAULT_AS_OF
    return m.RegistryPricingProvider(rates=records, conversions=m.DEFAULT_MODEL_CONVERSIONS, as_of=as_of)


def _split(s):
    cid, _, rest = s.partition(": ")
    return {"component_id": cid, "reason": rest or s}


def shape(m, result, rates, areas=None):
    d = result.to_dict()
    totals = []
    c2 = lambda x: None if x is None else float(f"{x:.2f}")   # same rounding as the calculator's format_summary
    for sc in d["scenarios"]:
        t = d["totals"][sc]
        core = result.cost_by_component(sc, engines=CORE_ENGINES)   # calculator's own slice: processing + SQL + DataSync
        totals.append({"scenario": sc, "label": "STRESS (operating sensitivity, not a forecast)" if sc == "STRESS" else sc,
                       "recurring_monthly_usd": c2(t["recurring_monthly_usd"]), "core_monthly_usd": c2(core),
                       "annual_usd": c2(t["annual_recurring_usd"]), "one_time_usd": c2(t["one_time_usd"]),
                       "first_year_usd": c2(t["first_year_usd"]), "databricks_dbu": c2(t["databricks_dbu_monthly"]),
                       "databricks_usd": c2(t["databricks_monthly_usd"]), "aws_usd": c2(t["aws_monthly_usd"]),
                       "pending_items": t["pending_recurring_items"] + t["pending_one_time_items"], "status": t["status"]})
    lines = [{**li, "warnings": "; ".join(li["warnings"])} for li in d["line_items"]]
    decisions = [{**x, "eligible": ", ".join(x["eligible"])} for x in d["compute_decisions"]]
    used = sorted({f"{li['rate_status']} ${li['rate']:g}/{li['unit']} - {li['rate_source']}" for li in d["line_items"] if li["rate"] is not None})
    return {"status": "OK", "errors": [],
            "header": {"calculator_version": d["calculator_version"], "use_case_id": d["use_case_id"], "use_case_name": d["use_case_name"],
                       "generated_at": d["generated_at"], "rate_card_source": (rates or {}).get("source"),
                       "rate_card_as_of": (rates or {}).get("as_of"), "calibration_used": d["calibration_used"]},
            "totals": totals, "line_items": lines, "compute_decisions": decisions,
            "confidence": d["overall_confidence"],
            "pending": [_split(s) for s in d["missing_inputs"]],
            "assumptions": d["assumptions_used"], "warnings": d["warnings"],
            "scope": {"included": d["scope_included"], "excluded": d["scope_excluded"], "rates_used": used},
            "areas": areas or [], "notes": d["notes"], "summary": m.format_summary(result), "disclaimer": DISCLAIMER}


def run(m, request, rates, overrides=None, named=None):
    """Entry point used by the Unity Catalog function. Always returns JSON text.
    named = True / False runs the input check first (named use case / ad-hoc or pasted JSON): if anything required is
    missing or invalid, nothing is priced and status NEEDS_INPUT lists each question. named = None skips the check."""
    if named is not None:
        blocking = [r for r in check(m, request, overrides, named) if r["blocking"]]
        if blocking:
            step = ("Preserve the original request and all supplied facts. Merge only the user answers into "
                    "their request sections and explicit scope states into _areas; never infer NOT_APPLICABLE. "
                    "For prose/rows use _first_estimate=true, omit missing defaultable quantities, and retain "
                    "unknown scope. Ask only about unresolved invalid, conflicting or unsupported inputs. "
                    "Run dcp_check_inputs(p_request => updated_json) again; when READY run "
                    "dcp_calc_totals(p_request => updated_json) with identical JSON. Do not use the legacy input builder.")
            return json.dumps({"status": "NEEDS_INPUT", "next_step": step, "totals": [], "line_items": [], "compute_decisions": [], "confidence": None,
                               "errors": [f"{r['issue']} {r['field']}" + (f" ({r['component_id']})" if r["component_id"] else "")
                                          + (f", received {r['received']}" if r["received"] is not None else "") + f": {r['question']}"
                                          for r in blocking],
                               "pending": [], "assumptions": [], "warnings": [], "scope": None, "notes": [],
                               "header": {"calculator_version": getattr(m, "CALCULATOR_VERSION", None)}, "summary": None,
                               "disclaimer": DISCLAIMER})
    try:
        req = json.loads(request) if isinstance(request, str) else request
        rt = json.loads(rates) if isinstance(rates, str) and rates else (rates or {})
        rt = apply_aws_rates(req, rt)
        ov = json.loads(overrides) if isinstance(overrides, str) and overrides else (overrides or {})
        if not isinstance(req, dict):
            raise ValueError(f"Request must be a JSON object, got {type(req).__name__}.")
        if not isinstance(ov, dict):
            raise ValueError("Overrides must be a JSON object of field: value pairs.")
        built = build_request(m, req, ov)
        result = m.estimate(built, build_pricing(m, rt))
        _, defaults = prepare_defaults(m, _apply_paths(json.loads(json.dumps(req)), ov)) if "preset" not in req else (req, [])
        if defaults:
            result.assumptions_used.extend("Default applied: " + row["field"] + " = " + json.dumps(row["value"]) for row in defaults)
        cost_defaults = [row for row in defaults if row["affects_cost"]]
        if cost_defaults:
            result.overall_confidence = {**result.overall_confidence, "rating": "LOW",
                "reason": "LOW confidence: omitted inputs used calculator or supplemental planning defaults: " +
                          "; ".join(row["field"] + " = " + json.dumps(row["value"]) for row in cost_defaults) +
                          ". Replace these defaults with measured workload values for a more reliable estimate."}
        prepared, _ = prepare_defaults(m, _apply_paths(json.loads(json.dumps(req)), ov))
        output = shape(m, result, rt, area_states(built, prepared.get("_areas"), named))
        if req.get("_first_estimate") is True:
            unknown = [row["area"] for row in output["areas"] if row["state"] in ("UNKNOWN", "UNCONFIRMED")]
            pending = [{"component_id": area, "reason": "Scope unresolved; not estimated or counted as zero."} for area in unknown]
            metadata = req.get("metadata") or {}
            deferred = metadata.get("deferred_inputs", []) if isinstance(metadata, dict) else []
            if isinstance(deferred, list):
                for index, item in enumerate(deferred):
                    if isinstance(item, dict):
                        pending.append({"component_id": str(item.get("component_id") or item.get("area") or f"deferred-{index+1}"),
                                        "reason": "Deferred; not estimated: " + str(item.get("reason") or "needs clarification")})
            output["notes"].insert(0, "FIRST ESTIMATE: provisional estimate for priced areas; see pending scope and assumptions.")
            if pending:
                reason = "First estimate is incomplete. Not estimated: " + "; ".join(row["component_id"] + ": " + row["reason"] for row in pending)
                output["warnings"].append(reason)
                output["pending"].extend(pending)
                for total in output["totals"]:
                    total["pending_items"] += len(pending)
                    total["status"] = "PARTIAL_PENDING_INPUTS"
                output["confidence"] = {**output["confidence"], "rating": "LOW",
                                        "reason": reason + " " + output["confidence"]["reason"]}
            output["summary"] = "FIRST ESTIMATE — provisional priced-area subtotal.\n" + output["summary"]
            if pending:
                output["summary"] += "\n" + reason
        fallback_lines = [li for li in output['line_items'] if 'fallback price used' in str(li.get('warnings', ''))]
        if fallback_lines:
            message = 'PROVISIONAL estimate, not a governed estimate: fallback prices used. ' + '; '.join(sorted({li['warnings'] for li in fallback_lines}))
            output['notes'].insert(0, message)
            output['warnings'].append(message)
            output['confidence'] = {**output['confidence'], 'rating': 'LOW', 'reason': message}
            output['summary'] = message + '\n' + output['summary']
        return json.dumps(output, default=str)
    except (ValueError, TypeError) as e:
        msgs = [x.strip(" -") for x in str(e).replace("Invalid estimate request:", "").split("\n") if x.strip(" -")]
        return json.dumps({"status": "REJECTED", "errors": msgs, "totals": [], "line_items": [], "compute_decisions": [],
                           "confidence": None, "pending": [], "assumptions": [], "warnings": [], "scope": None, "notes": [],
                           "header": {"calculator_version": getattr(m, "CALCULATOR_VERSION", None)}, "summary": None,
                           "disclaimer": DISCLAIMER})


# ---- input check: run BEFORE estimating, so missing or mistyped inputs are asked for instead of priced as PENDING ----
# REQUIRED = no calculator default exists, so the cost would come back PENDING (or the request would be rejected).
# Omitted required quantities receive the explicit planning baselines above before checks.
# Supplied values (including null) and scope are preserved. No pricing math is performed here.

SECTIONS = (("processing", "ProcessingComponent", True), ("sql", "SqlReporting", False),
            ("transfer", "DataTransfer", False), ("storage", "AwsStorage", False),
            ("model_endpoints", "ModelEndpoint", True), ("one_time_model_jobs", "OneTimeModelJob", True))
STREAMING_MODES = ("TRUE_CONTINUOUS_LOW_LATENCY", "INCREMENTAL_AVAILABLE_NOW", "UNCONFIRMED")
LATENCIES = ("SECONDS", "MINUTES_OR_MORE", "UNCONFIRMED")
QUESTIONS = {
    "use_case_id": "What ID should this use case have (for example NEW_WORKLOAD_01)?",
    "use_case_name": "What is the business name of this use case?",
    "workload_type": "Which workload type is it: CONTINUOUS_STREAMING, EVENT_DRIVEN_BATCH, SCHEDULED_BATCH, ML_TRAINING or BATCH_SCORING?",
    "runtime_hours_expected": "How many hours does each run take (optionally a low and high)?",
    "runtime_hours_low": "What is the shortest runtime per run, in hours?",
    "runtime_hours_high": "What is the longest runtime per run, in hours?",
    "runs_per_month": "How many runs per month?",
    "concurrent_users": "How many concurrent SQL users are there?",
    "daily_gb_expected": "How many GB move through DataSync per day (0 if there is only a one-time migration)?",
    "daily_gb_low": "What is the lowest daily DataSync volume, in GB?",
    "daily_gb_high": "What is the highest daily DataSync volume, in GB?",
    "retained_tb": "How many TB are retained in S3?",
    "files_per_day": "How many files are written to S3 per day?",
    "s3_read_requests_per_file": "How many times is each file read?",
    "s3_write_requests_per_file": "How many S3 write requests are made per file?",
    "kms_requests_per_encrypted_file": "How many KMS requests are made per encrypted file?",
    "model": "Which model is called?",
    "calls_per_day": "How many model calls are made per day?",
    "input_tokens_expected": "How many input tokens per call (or a low and high)?",
    "output_tokens_expected": "How many output tokens per call (or a low and high)?",
    "input_tokens_low": "What is the low input token count?",
    "input_tokens_high": "What is the high input token count?",
    "output_tokens_low": "What is the low output token count?",
    "output_tokens_high": "What is the high output token count?",
}
# Guided intake: every field a technician can be asked about, per area (internal fields such as evidence are left out).
# REQUIRED = no default (the cost would be PENDING); DEFAULT = the calculator applies a planning default - show it.
INTAKE_REQUIRED = {"processing": ("workload_type", "runtime_hours_expected", "runs_per_month"), "sql": ("concurrent_users",),
                   "transfer": ("daily_gb_expected",), "storage": ("retained_tb", "files_per_day", "s3_read_requests_per_file"),
                   "model_endpoints": ("model", "calls_per_day", "input_tokens_expected", "output_tokens_expected"),
                   "one_time_model_jobs": ("model", "input_tokens_low", "input_tokens_high", "output_tokens_low", "output_tokens_high")}
INTAKE_SKIP = {"component_id", "name", "evidence", "dbu_per_hour_basis", "dbu_per_hour_evidence", "role", "description"}
QUESTIONS.update({
    "quantity": "How many identical copies of this workload run?", "pattern": "What is the run pattern: CONTINUOUS, SCHEDULED or AS_NEEDED?",
    "dbu_per_hour": "Is the DBU per hour known (for example from a test run)?", "requires_gpu": "Does it need GPUs?",
    "requires_custom_runtime": "Does it need a custom runtime?", "requires_custom_networking": "Does it need custom networking?",
    "declarative_pipeline_preferred": "Should it run as a declarative (Lakeflow) pipeline?",
    "streaming_mode": "Is the streaming truly continuous low-latency, or incremental (available-now)?",
    "latency_requirement": "What latency is needed: seconds, or minutes or more?",
    "working_days_per_month": "How many working days per month are the reports used?", "total_users": "How many users in total?",
    "transfer_days_per_month": "On how many days per month does data move?",
    "initial_transfer_gb": "Is there a one-time migration, and how many GB?",
    "encrypted_files_per_day": "How many files per day are encrypted with KMS?", "kms_keys": "How many customer-managed KMS keys?",
    "days_per_month": "On how many days per month are files written?",
    "request_assumptions_confirmed": "Are the S3 / KMS requests-per-file values confirmed?",
    "serving_mode": "Is the model billed pay-per-token?", "api_calls": "How many API calls does the one-time job make?"})
SCENARIO_BOUND = {"LOW": "low", "EXPECTED": "expected", "HIGH": "high", "STRESS": "high"}
# Every calculator area must be INCLUDED (it has inputs), EXCLUDED, UNKNOWN or NOT_APPLICABLE before an estimate is final.
# The state of an area without inputs is given in the request as "_areas" (keys starting with _ are ignored by the calculator).
AREAS = {"processing": "Databricks processing (streaming or batch jobs)", "sql": "SQL reporting / dashboards",
         "transfer": "AWS DataSync transfer or migration", "storage": "S3 storage, requests and KMS",
         "model_endpoints": "model API endpoints (pay per token)", "one_time_model_jobs": "one-time model jobs (e.g. initial indexing)"}
AREA_STATES = ("INCLUDED", "EXCLUDED", "UNKNOWN", "NOT_APPLICABLE")
AREA_NEEDS = {"processing": "the workload type, runtime per run and runs per month", "sql": "the number of concurrent SQL users",
              "transfer": "the GB per day moved through DataSync", "storage": "the TB retained, files written per day and reads per file",
              "model_endpoints": "the model, calls per day and input / output tokens per call",
              "one_time_model_jobs": "the model and the total input / output token range"}


def _has(section):
    return bool(section) if isinstance(section, list) else section is not None


def area_states(req, raw=None, named=None):
    """State of each calculator area for the result: INCLUDED when it has inputs, else the state given in _areas.
    A named use case keeps the scope it was presented with, so its areas without inputs are NOT_APPLICABLE."""
    raw = {str(k).lower(): str(v).upper() for k, v in raw.items()} if isinstance(raw, dict) else {}
    out = []
    for a in AREAS:
        state = "INCLUDED" if _has(getattr(req, a, None)) else raw.get(a) or ("NOT_APPLICABLE" if named else "UNCONFIRMED")
        out.append({"area": a, "state": state})
    return out


class _Issues:
    def __init__(self):
        self.rows = []

    def add(self, section, cid, field, issue, expected, received=None, blocking=True, question=None):
        self.rows.append({"section": section, "component_id": cid, "field": field, "issue": issue, "blocking": blocking,
                          "expected": expected, "received": None if received is None else json.dumps(received, default=str),
                          "question": question or QUESTIONS.get(field) or f"Please provide {field} for {cid or section}."})

    def has(self, section, cid, field):
        return any(r["section"] == section and r["component_id"] == cid and r["field"] == field for r in self.rows)


def _is_num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def _check_types(m, typ, d, section, cid, out):
    """Every supplied value must have the declared type: numbers as numbers (30, not "30"), true/false, text."""
    import difflib, math
    allowed = {f.name: f for f in m.fields(typ)}
    for k, v in d.items():
        if k.startswith("_"):
            continue
        if k not in allowed:
            near = difflib.get_close_matches(k, list(allowed), 1)
            out.add(section, cid, k, "UNKNOWN_FIELD", f"one of {sorted(allowed)}", k,
                    question=f"{k!r} is not a {section} field" + (f" - did you mean {near[0]!r}?" if near else "; please remove or rename it."))
            continue
        if v is None:
            continue
        f_, t = allowed[k], m._type_text(allowed[k])
        if m._is_numeric_field(f_):
            whole = t in ("int", "Optional[int]")
            if not _is_num(v):
                out.add(section, cid, k, "WRONG_TYPE", "a whole number" if whole else "a number", v,
                        question=f"{k} must be a number without quotes (got {v!r}). What is the correct value?")
            elif not math.isfinite(v) or v < 0:
                out.add(section, cid, k, "INVALID_VALUE", "a number of 0 or more", v,
                        question=f"{k} cannot be {v!r}. What is the correct value (0 or more)?")
            elif whole and v != int(v):
                out.add(section, cid, k, "WRONG_TYPE", "a whole number", v,
                        question=f"{k} must be a whole number (got {v!r}). What is the correct value?")
        elif m._is_bool_field(f_) and not isinstance(v, bool):
            out.add(section, cid, k, "WRONG_TYPE", "true or false", v, question=f"Is {k} true or false (got {v!r})?")
        elif m._is_str_field(f_) and not isinstance(v, str):
            out.add(section, cid, k, "WRONG_TYPE", "text", v, question=f"{k} must be text (got {v!r}). What is the correct value?")
        elif t.startswith("Optional[Dict") and not (isinstance(v, dict) and all(_is_num(x) for x in v.values())):
            out.add(section, cid, k, "WRONG_TYPE", 'a scenario map such as {"EXPECTED": 1.0, "HIGH": 1.5}', v)
    for k in m._required_fields(typ):
        if d.get(k) is None:
            out.add(section, cid, k, "MISSING", "required", None)


def _check_enum(d, field, values, section, cid, out):
    v = d.get(field)
    if isinstance(v, str) and v not in values:
        out.add(section, cid, field, "INVALID_VALUE", f"one of {list(values)}", v,
                question=f"{field} {v!r} is not recognised. Which one applies: {', '.join(values)}?")


def _need(d, field, section, cid, out):
    if d.get(field) is None and not out.has(section, cid, field):
        out.add(section, cid, field, "MISSING", "required: no default, the cost would be PENDING", None)


def _check_range(d, base, scenarios, section, cid, out, has_expected=True):
    """A low / expected / high value per scenario. The expected value (or, without an expected field, low and high)
    is required; a missing low or high bound only leaves that scenario PENDING, so it is reported but not blocking."""
    lo, ex, hi = (d.get(f"{base}_{b}") for b in ("low", "expected", "high"))
    if has_expected:
        if ex is None and lo is None and hi is None:
            _need(d, f"{base}_expected", section, cid, out)
            return
        if ex is None and "EXPECTED" in scenarios and not (base.endswith("tokens") and lo is not None and hi is not None):
            _need(d, f"{base}_expected", section, cid, out)
    else:
        for b in ("low", "high"):
            _need(d, f"{base}_{b}", section, cid, out)
        return
    for sc in scenarios:
        b = SCENARIO_BOUND.get(sc)
        if b in ("low", "high") and d.get(f"{base}_{b}") is None and not out.has(section, cid, f"{base}_{b}"):
            out.add(section, cid, f"{base}_{b}", "RANGE_BOUND_MISSING", f"optional: without it {sc} is PENDING", None, blocking=False)


def _check_request(m, d, out):
    if not isinstance(d, dict):
        out.add("request", None, "request", "WRONG_TYPE", "a JSON object", d, question="Please send the request as a JSON object.")
        return
    if "_first_estimate" in d and not isinstance(d["_first_estimate"], bool):
        out.add("request", None, "_first_estimate", "WRONG_TYPE", "true or false", d["_first_estimate"])
    top = {k: v for k, v in d.items() if k not in {s for s, _, _ in SECTIONS} and k != "assumptions"}
    _check_types(m, m.EstimateRequest, top, "request", None, out)
    scenarios = d.get("scenarios") or ["LOW", "EXPECTED", "HIGH"]
    if not isinstance(scenarios, list) or [s for s in scenarios if s not in m.SCENARIOS_ALL]:
        out.add("request", None, "scenarios", "INVALID_VALUE", f"a list drawn from {list(m.SCENARIOS_ALL)}", scenarios)
        scenarios = ["LOW", "EXPECTED", "HIGH"]
    present = 0
    convs = {(c.model, c.serving_mode) for c in m.DEFAULT_MODEL_CONVERSIONS}
    for key, cls, is_list in SECTIONS:
        val = d.get(key)
        if val is None:
            continue
        if is_list and not isinstance(val, list) or not is_list and not isinstance(val, dict):
            out.add(key, None, key, "WRONG_TYPE", "a list of objects" if is_list else "a JSON object", val,
                    question=f"{key} must be {'a list of objects' if is_list else 'a JSON object'}. Please resend it.")
            continue
        for n, item in enumerate(val if is_list else [val]):
            label = f"{key}[{n}]" if is_list else key
            if not isinstance(item, dict):
                out.add(key, None, label, "WRONG_TYPE", "a JSON object", item, question=f"{label} must be a JSON object.")
                continue
            present += 1
            cid = item.get("component_id") if isinstance(item.get("component_id"), str) else label
            _check_types(m, getattr(m, cls), item, key, cid, out)
            if key == "processing":
                _check_enum(item, "workload_type", m.WORKLOAD_TYPES, key, cid, out)
                _check_enum(item, "streaming_mode", STREAMING_MODES, key, cid, out)
                _check_enum(item, "latency_requirement", LATENCIES, key, cid, out)
                _check_enum(item, "dbu_per_hour_evidence", m.Evidence.ALL, key, cid, out)
                if _is_num(item.get("quantity")) and item["quantity"] < 1:
                    out.add(key, cid, "quantity", "INVALID_VALUE", "1 or more", item["quantity"],
                            question="How many identical copies of this workload run (1 or more)?")
                if item.get("workload_type") in m.WORKLOAD_TYPES and item["workload_type"] != "CONTINUOUS_STREAMING":
                    _check_range(item, "runtime_hours", scenarios, key, cid, out)
                    if item["workload_type"] != "EVENT_DRIVEN_BATCH":   # event-driven has a planning default
                        _need(item, "runs_per_month", key, cid, out)
            elif key == "sql":
                if _is_num(item.get("concurrent_users")) and item["concurrent_users"] < 1:
                    out.add(key, cid, "concurrent_users", "INVALID_VALUE", "1 or more", item["concurrent_users"])
            elif key == "transfer":
                _check_range(item, "daily_gb", scenarios, key, cid, out)
            elif key == "storage":
                for f_ in ("retained_tb", "files_per_day", "s3_read_requests_per_file"):
                    _need(item, f_, key, cid, out)
                if "s3_write_requests_per_file" in item:
                    _need(item, "s3_write_requests_per_file", key, cid, out)
                if (item.get("encrypted_files_per_day") or 0) and "kms_requests_per_encrypted_file" in item:
                    _need(item, "kms_requests_per_encrypted_file", key, cid, out)
            else:   # model_endpoints, one_time_model_jobs
                mode = item.get("serving_mode") or "PAY_PER_TOKEN"
                known = sorted(mm for mm, sm in convs if sm == mode)
                if mode != "PAY_PER_TOKEN":
                    out.add(key, cid, "serving_mode", "INVALID_VALUE", "PAY_PER_TOKEN", mode,
                            question="Only pay-per-token model serving can be estimated here. Is it PAY_PER_TOKEN?")
                elif isinstance(item.get("model"), str) and item["model"] not in known:
                    out.add(key, cid, "model", "INVALID_VALUE", f"one of {known}", item["model"],
                            question=f"Model {item['model']!r} has no pricing. Which of these is it: {', '.join(known)}?")
                for base in ("input_tokens", "output_tokens"):
                    _check_range(item, base, scenarios, key, cid, out, has_expected=(key == "model_endpoints"))
    raw = d.get("_areas")
    if raw is not None and not isinstance(raw, dict):
        out.add("request", None, "_areas", "WRONG_TYPE", 'an object such as {"transfer": "NOT_APPLICABLE"}', raw)
        raw = {}
    raw = raw or {}
    for k in raw:
        if k not in AREAS:
            out.add("request", None, f"_areas.{k}", "UNKNOWN_FIELD", f"one of {list(AREAS)}", k,
                    question=f"{k!r} is not a calculator area. The areas are: {', '.join(AREAS)}.")
    unconfirmed = []
    for a, label in AREAS.items():
        state = raw.get(a)
        if isinstance(state, str):
            state = state.upper()
        if state is not None and state not in AREA_STATES:
            out.add("request", None, f"_areas.{a}", "INVALID_VALUE", f"one of {list(AREA_STATES)}", raw.get(a),
                    question=f"Is {label} Included, Excluded, Unknown or Not Applicable?")
        elif _has(d.get(a)):
            if state in ("EXCLUDED", "NOT_APPLICABLE"):
                out.add(a, None, f"_areas.{a}", "INVALID_VALUE", "INCLUDED (inputs were supplied)", raw.get(a),
                        question=f"{label} has inputs but is marked {state}. Should it be included, or should its inputs be removed?")
        elif state == "INCLUDED":
            out.add(a, None, a, "MISSING", "required: the area is included but has no inputs", None,
                    question=f"{label} is included: what are {AREA_NEEDS[a]}?")
        elif state is None:
            unconfirmed.append(a)
    if unconfirmed and present:
        out.add("request", None, "_areas", "AREA_UNCONFIRMED", f"each of {unconfirmed} marked {'/'.join(AREA_STATES)}", ",".join(unconfirmed),
                question="Before the estimate is final, every calculator area must be confirmed. For each of these, is it Included "
                         "(then give its inputs), Excluded, Unknown or Not Applicable: "
                         + "; ".join(AREAS[a] for a in unconfirmed) + "?")
    if not present and "INCLUDED" not in {str(v).upper() for v in raw.values()}:
        out.add("request", None, "workload", "NO_WORKLOAD", "at least one section", None,
                question="What should be estimated? Describe the processing workload (type, runtime per run, runs per month), "
                         "SQL users, daily DataSync GB, S3 storage (TB, files per day, reads per file) or model calls and tokens.")


def check(m, request, overrides=None, named=False):
    """List what must be supplied or corrected before estimating. Named use cases were validated when they were loaded,
    so only the request as built (with any what-if overrides) is validated; ad-hoc and pasted JSON requests are also
    checked for every input that has no calculator default. Anything the calculator itself would reject is reported too."""
    out = _Issues()
    try:
        req = json.loads(request) if isinstance(request, str) else request
    except json.JSONDecodeError as e:
        out.add("request", None, "request", "NOT_JSON", "valid JSON", None,
                question=f"The request is not valid JSON ({e.msg} at line {e.lineno}, column {e.colno}). Please correct and resend it.")
        return out.rows
    try:
        ov = json.loads(overrides) if isinstance(overrides, str) and overrides else (overrides or {})
    except json.JSONDecodeError as e:
        out.add("overrides", None, "overrides", "NOT_JSON", "valid JSON", None,
                question=f"The what-if changes are not valid JSON ({e.msg}). Please resend them as field: value pairs.")
        return out.rows
    if not named and isinstance(req, dict) and "preset" not in req:
        try:
            _check_request(m, prepare_defaults(m, _apply_paths(json.loads(json.dumps(req)), ov))[0] if isinstance(ov, dict) else req, out)
        except (ValueError, TypeError) as e:
            out.add("request", None, "_model_planning", "INVALID_VALUE", "valid planning scenario", None, question=str(e))
    if not any(r["blocking"] for r in out.rows):
        try:   # the calculator's own validation, so the check is never looser than the estimate
            if not isinstance(req, dict):
                raise ValueError(f"Request must be a JSON object, got {type(req).__name__}.")
            if not isinstance(ov, dict):
                raise ValueError("Overrides must be a JSON object of field: value pairs.")
            m.validate_request(build_request(m, req, ov))
        except (ValueError, TypeError) as e:
            for msg in [x.strip(" -") for x in str(e).replace("Invalid estimate request:", "").split("\n") if x.strip(" -")]:
                out.add("request", None, "request", "INVALID_VALUE", "a valid request", None, question=f"{msg}. Please correct it.")
    return out.rows


def run_check(m, request, overrides=None, named=False):
    """Entry point used by the Unity Catalog function dcp_check. Always returns JSON text."""
    rows = check(m, request, overrides, named)
    return json.dumps({"status": "NEEDS_INPUT" if any(r["blocking"] for r in rows) else "READY", "issues": rows}, default=str)


def intake_questions(m):
    """Rows (area, field, type, requirement, default_value, question) for the guided intake, from the request schema."""
    from dataclasses import MISSING
    classes = dict((key, cls) for key, cls, _ in SECTIONS)
    rows = []
    for area, cls in classes.items():
        for f_ in m.fields(getattr(m, cls)):
            if f_.name in INTAKE_SKIP:
                continue
            default = None if f_.default is MISSING else f_.default
            req = "REQUIRED" if f_.name in INTAKE_REQUIRED[area] else ("DEFAULT" if default is not None else "OPTIONAL")
            if area == "processing" and f_.name == "runs_per_month":
                req = "DEFAULT for scheduled/scoring/training batch; EVENT_DRIVEN_BATCH uses scenario planning runs; not used for CONTINUOUS_STREAMING"
            elif area == "processing" and f_.name == "runtime_hours_expected":
                req = "DEFAULT for batch types; not used for CONTINUOUS_STREAMING"
            baseline = REQUIRED_DEFAULTS.get(area, {})
            if f_.name in baseline:
                if default is None:
                    default = baseline[f_.name]
                if not req.startswith("DEFAULT"):
                    req = "DEFAULT (omitted only; explicit null remains unknown)"
            rows.append((area, f_.name, m._type_text(f_), req, None if default is None else json.dumps(default),
                         QUESTIONS.get(f_.name) or f"{f_.name.replace('_', ' ').capitalize()}?"))
    return rows

'''
if "dcp_adapter_" + KEY not in sys.modules:
    for name, code in (('dcp_estimator', DCP_SOURCE_0), ('aws_pricing', DCP_SOURCE_1), ('dcp_adapter', DCP_SOURCE_2)):
        mod = types.ModuleType(name)
        sys.modules[name] = mod
        exec(compile(textwrap.dedent(code), name + '.py', 'exec'), mod.__dict__)
        sys.modules[name + '_' + KEY] = mod
return sys.modules["dcp_adapter_" + KEY].run(sys.modules["dcp_estimator_" + KEY], request, rates, overrides, named)
$$
-- @@
CREATE OR REPLACE FUNCTION __FQ__.dcp_check(request STRING, overrides STRING, named BOOLEAN)
RETURNS STRING
LANGUAGE PYTHON
COMMENT 'DCP input check (calculator v4.0.2, calculator/dcp_adapter.py check): lists every required input that is missing (no calculator default, so the cost would be PENDING), every value of the wrong type or out of range, and anything the calculator would reject. Returns status READY or NEEDS_INPUT. Internal: call through dcp_check_inputs.'
AS $$
import sys, types, textwrap
KEY = "a1f6ae001e"
DCP_SOURCE_0 = r'''
"""
DCP Smart Estimation Calculator - reusable core module
======================================================

Version: 4.0.2 (input-hardening update of 4.0.1; no change to any calculated figure)

PURPOSE
-------
Produce a repeatable, explainable *planning* estimate for a proposed workload from
structured inputs. This is an internal planning estimate, not an invoice or a
committed run rate.

HOW AN ESTIMATE FLOWS THROUGH THE CALCULATOR
--------------------------------------------
    Inputs -> Validation -> Rates -> Compute selection -> Engines -> Totals -> Confidence -> Output

FILE LAYOUT
-----------
    Part 1  Vocabulary          Status, treatment, evidence, and scenario constants
    Part 2  Rates               Rate records, model conversions, pricing providers
    Part 3  Inputs              EstimateRequest and its building blocks
    Part 4  Validation          Reject bad inputs before any math runs
    Part 5  Compute selection   Which Databricks compute option fits a workload
    Part 6  Engines             Five engines that turn inputs into priced line items
    Part 7  Orchestration       estimate(): runs the engines, totals, and confidence
    Part 8  Output              EstimateResult, tables, plain-language summary
    Part 9  Presets             SEND_US01, AI_RAG_MODEL_API, and the new-workload template
    Part 10 Databricks helpers  Optional live rates and historical calibration (Spark)

CORE vs ADD-ONS
---------------
Parts 1-8 are the core. They are pure Python, have no Spark or widget dependency,
and contain no customer-specific values. Part 9 holds presets: each preset only
*builds an EstimateRequest*; it never calculates. Part 10 is optional and only runs
inside Databricks.

USAGE
-----
    from dcp_estimator import estimate, load_preset, EstimateRequest, format_summary

    request = load_preset("SEND_US01")              # a known workload
    request = EstimateRequest.from_json(text)       # or a brand-new workload
    result = estimate(request)
    print(format_summary(result))

GUARDRAILS (apply everywhere)
-----------------------------
* Missing values stay PENDING. They are never silently treated as zero.
* A confirmed zero is different from a missing value.
* Rates must match exactly (provider, SKU, unit, region, effective date). No substitution.
* Recurring monthly costs and one-time costs are always kept separate.
* Every priced line carries its quantity, unit, rate, rate source, and formula.
* Planning assumptions are labeled as assumptions and lower the confidence rating.
* Same request + same rates + same calibration always gives the same result.
* Bad input fails with a clear ValueError that names the field, never a crash in the math.

CHANGE HISTORY
--------------
    4.0.2  Input hardening. Type checks on every numeric, true/false, and text field;
           null list sections mean none; clear errors for missing fields and invalid
           JSON; assumption overrides checked for shape and value; live account rates
           now match region, effective date, cloud, currency, and unit, read one named
           price column, and flag differences from the approved list. No calculated
           figure changed. Tests: 42 -> 51.
    4.0.1  Clean refactor of v3.9.1.14 BETA: one engine, one entry point, presets as inputs only.
"""

from __future__ import annotations

import json
import math
from dataclasses import asdict, dataclass, field, fields
from datetime import datetime, timezone
from typing import Any, Dict, List, Optional, Protocol, Tuple

CALCULATOR_VERSION = "4.0.2"
DEFAULT_AS_OF = "2026-10-05"


# =============================================================================
# PART 1  VOCABULARY
# =============================================================================

SCENARIOS_ALL = ("LOW", "EXPECTED", "HIGH", "STRESS")
"""LOW / EXPECTED / HIGH form the planning range. STRESS is an operating sensitivity,
not a forecast."""

# Historical calibration returns 25th, 50th, and 75th percentiles. This maps each
# scenario to the percentile it uses.
SCENARIO_PERCENTILE_INDEX = {"LOW": 0, "EXPECTED": 1, "HIGH": 2, "STRESS": 2}


class RateStatus:
    GOVERNED = "GOVERNED"                      # confirmed account rate
    VALIDATED_OBSERVED = "VALIDATED_OBSERVED"  # validated from billing exports
    REFERENCE_ONLY = "REFERENCE_ONLY"          # planning fallback, flagged in output
    PENDING = "PENDING"                        # no usable rate; cost is not calculated

    USABLE = {GOVERNED, VALIDATED_OBSERVED, REFERENCE_ONLY}


class Treatment:
    INCLUDED = "INCLUDED"   # counted in totals
    PENDING = "PENDING"     # cannot be priced yet; listed, not counted, never zero
    EXCLUDED = "EXCLUDED"   # deliberately out of scope


class Recurrence:
    MONTHLY = "RECURRING_MONTHLY"
    ONE_TIME = "ONE_TIME"


class Evidence:
    """How well-supported a quantity is. Drives the overall confidence rating."""
    CONFIRMED = "CONFIRMED"                      # supplied and confirmed by the team, or measured
    RANGE_DERIVED = "RANGE_DERIVED"              # derived from a team-supplied low/high range
    PLANNING_ASSUMPTION = "PLANNING_ASSUMPTION"  # calculator default, proxy, or unconfirmed frequency

    ALL = (CONFIRMED, RANGE_DERIVED, PLANNING_ASSUMPTION)


WORKLOAD_TYPES = (
    "CONTINUOUS_STREAMING",
    "EVENT_DRIVEN_BATCH",
    "SCHEDULED_BATCH",
    "ML_TRAINING",
    "BATCH_SCORING",
)


# =============================================================================
# PART 2  RATES AND PRICING PROVIDERS
# =============================================================================

@dataclass(frozen=True)
class RateRecord:
    """One price for one billing unit.

    `rate` is USD per `unit`. Units that include a count, such as REQUEST_1000,
    mean the rate is per 1,000 requests.
    """
    provider: str               # DATABRICKS or AWS
    service: str                # JOBS, SQL, S3, KMS, DATASYNC, FOUNDATION_MODEL_API, ...
    sku: str                    # exact SKU or AWS usage type
    unit: str                   # DBU, GB, GB_MONTH, REQUEST_1000, REQUEST_10000, KEY_MONTH
    region: str
    rate: Optional[float]
    status: str
    source: str
    effective_start: str = "2026-01-01"
    effective_end: Optional[str] = None
    observed_rate: Optional[float] = None   # reference only, never applied by default
    notes: str = ""


@dataclass(frozen=True)
class ModelConversion:
    """Databricks DBUs consumed per 1 million tokens for one exact model."""
    model: str
    serving_mode: str
    account_sku: str
    input_dbu_per_million: Optional[float]
    output_dbu_per_million: Optional[float]
    cache_dbu_per_million: Optional[float]
    status: str
    source: str
    effective_start: str = "2026-09-21"
    effective_end: Optional[str] = None


@dataclass(frozen=True)
class RateQuote:
    """What a pricing provider returns for one lookup."""
    rate: Optional[float]
    status: str
    source: str
    warning: Optional[str] = None

    @property
    def usable(self) -> bool:
        return self.rate is not None and self.status in RateStatus.USABLE


DEFAULT_RATE_REGISTRY: Tuple[RateRecord, ...] = (
    # --- Databricks (account rates from system.billing.account_prices) --------------
    RateRecord("DATABRICKS", "JOBS", "ENTERPRISE_JOBS_SERVERLESS", "DBU", "US_EAST_1", 0.3465,
               RateStatus.GOVERNED, "system.billing.account_prices"),
    RateRecord("DATABRICKS", "SQL", "SQL_PRO", "DBU", "US_EAST_1", 0.4235,
               RateStatus.GOVERNED, "system.billing.account_prices"),
    RateRecord("DATABRICKS", "ALL_PURPOSE", "ENTERPRISE_ALL_PURPOSE_COMPUTE", "DBU", "US_EAST_1", 0.5005,
               RateStatus.GOVERNED, "system.billing.account_prices"),
    RateRecord("DATABRICKS", "ALL_PURPOSE", "ENTERPRISE_ALL_PURPOSE_SERVERLESS_COMPUTE", "DBU", "US_EAST_1", 0.7315,
               RateStatus.GOVERNED, "system.billing.account_prices"),
    RateRecord("DATABRICKS", "FOUNDATION_MODEL_API", "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE", "DBU", "US_EAST_1",
               0.0700, RateStatus.REFERENCE_ONLY, "Databricks public pricing cross-check",
               effective_start="2026-09-21",
               notes="Model account rate $0.07/DBU is a planning fallback until the exact account rate is resolved."),
    # --- AWS --------------------------------------------------------------------------
    RateRecord("AWS", "DATASYNC", "DataSync-Bytes", "GB", "US_EAST_1", 0.0125,
               RateStatus.VALIDATED_OBSERVED, "Cloudability validated sample", "2026-08-01",
               observed_rate=0.0095),
    RateRecord("AWS", "S3", "TimedStorage-ByteHrs", "GB_MONTH", "US_EAST_1", 0.023,
               RateStatus.REFERENCE_ONLY, "AWS S3 Standard list planning rate", "2026-08-01",
               observed_rate=0.02105655,
               notes="S3 storage uses the $0.023 list rate (matches the presented SEND figure); "
                     "Cloudability observed $0.0211. Standard to be decided."),
    RateRecord("AWS", "S3", "Requests-Tier1", "REQUEST_1000", "US_EAST_1", 0.005,
               RateStatus.VALIDATED_OBSERVED, "Cloudability August 2026 export", "2026-08-01",
               observed_rate=0.0038, notes="Write, copy, list requests."),
    RateRecord("AWS", "S3", "Requests-Tier2", "REQUEST_1000", "US_EAST_1", 0.0004,
               RateStatus.VALIDATED_OBSERVED, "Cloudability August 2026 export", "2026-08-01",
               observed_rate=0.000304, notes="Read requests."),
    RateRecord("AWS", "KMS", "KMS-Requests", "REQUEST_10000", "US_EAST_1", 0.03,
               RateStatus.VALIDATED_OBSERVED, "Cloudability validated sample", "2026-08-01",
               observed_rate=0.0228),
    RateRecord("AWS", "KMS", "KMS-Keys", "KEY_MONTH", "US_EAST_1", 1.00,
               RateStatus.VALIDATED_OBSERVED, "Cloudability validated sample", "2026-08-01",
               observed_rate=0.76),
)

DEFAULT_MODEL_CONVERSIONS: Tuple[ModelConversion, ...] = (
    ModelConversion("gpt-5.4-nano", "PAY_PER_TOKEN", "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE",
                    2.857, 17.857, 0.286, RateStatus.GOVERNED, "Databricks public pricing 2026-09-22"),
    ModelConversion("gte-large-en", "PAY_PER_TOKEN", "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE",
                    1.857, 0.0, None, RateStatus.GOVERNED, "Databricks public pricing 2026-09-22"),
    ModelConversion("gpt-5-4", "PAY_PER_TOKEN", "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE",
                    35.714, 214.286, 3.571, RateStatus.GOVERNED,
                    "Databricks public pricing 2026-09-22 (GPT-5.4 standard short context)"),
    ModelConversion("claude-sonnet-4-6", "PAY_PER_TOKEN", "ENTERPRISE_SERVERLESS_REAL_TIME_INFERENCE",
                    42.857, 214.286, 4.286, RateStatus.GOVERNED, "Databricks public pricing 2026-09-22"),
)


class PricingProvider(Protocol):
    """Anything that can answer rate and model-conversion questions.

    The engines only talk to this interface. To add the AWS Pricing Calculator API,
    implement a provider for AWS lookups and combine it with the registry using
    CompositePricingProvider. No engine code changes.
    """

    def get_rate(self, provider: str, sku: str, unit: str, region: str) -> RateQuote: ...

    def get_model_conversion(self, model: str, serving_mode: str) -> Tuple[Optional[ModelConversion], Optional[str]]: ...


def _is_effective(start: str, end: Optional[str], as_of: str) -> bool:
    return start <= as_of and (end is None or as_of < end)


class RegistryPricingProvider:
    """Default provider: exact-match lookups against the versioned registries."""

    def __init__(self, rates=DEFAULT_RATE_REGISTRY, conversions=DEFAULT_MODEL_CONVERSIONS,
                 as_of: str = DEFAULT_AS_OF):
        self.rates = tuple(rates)
        self.conversions = tuple(conversions)
        self.as_of = as_of

    def get_rate(self, provider, sku, unit, region) -> RateQuote:
        key = tuple(x.upper() for x in (provider, sku, unit, region))
        matches = [r for r in self.rates
                   if (r.provider.upper(), r.sku.upper(), r.unit.upper(), r.region.upper()) == key
                   and _is_effective(r.effective_start, r.effective_end, self.as_of)]
        if len(matches) != 1:
            return RateQuote(None, RateStatus.PENDING, "",
                             f"No single exact rate for {provider}/{sku}/{unit}/{region} "
                             f"(matches={len(matches)}). No substitution allowed.")
        r = matches[0]
        if r.status not in RateStatus.USABLE or r.rate is None:
            return RateQuote(None, RateStatus.PENDING, r.source, f"Rate {sku} is not usable ({r.status}).")
        warning = r.notes if r.status == RateStatus.REFERENCE_ONLY else None
        return RateQuote(float(r.rate), r.status, r.source, warning)

    def get_model_conversion(self, model, serving_mode):
        matches = [c for c in self.conversions
                   if c.model == model and c.serving_mode == serving_mode
                   and _is_effective(c.effective_start, c.effective_end, self.as_of)]
        if len(matches) != 1:
            return None, f"No single exact conversion for model {model!r} ({serving_mode}). No substitute model allowed."
        c = matches[0]
        if c.status not in (RateStatus.GOVERNED, RateStatus.VALIDATED_OBSERVED):
            return None, f"Conversion for {model!r} is {c.status}; not publishable."
        return c, None


class CompositePricingProvider:
    """Ask the primary provider first; fall back when it returns PENDING.

    Example (future):
        provider = CompositePricingProvider(AwsPricingApiProvider(...), RegistryPricingProvider())
    """

    def __init__(self, primary: PricingProvider, fallback: PricingProvider):
        self.primary, self.fallback = primary, fallback

    def get_rate(self, provider, sku, unit, region) -> RateQuote:
        quote = self.primary.get_rate(provider, sku, unit, region)
        return quote if quote.usable else self.fallback.get_rate(provider, sku, unit, region)

    def get_model_conversion(self, model, serving_mode):
        conv, warn = self.primary.get_model_conversion(model, serving_mode)
        return (conv, warn) if conv is not None else self.fallback.get_model_conversion(model, serving_mode)


class AwsPricingApiProvider:
    """Placeholder for the AWS Pricing Calculator API adapter (not yet implemented).

    Contract: receives the same (provider, sku, unit, region) lookup and returns a
    RateQuote in USD per the requested unit. Until connectivity, authentication, and
    service-code mapping are validated, it returns PENDING so the registry is used.
    """

    def get_rate(self, provider, sku, unit, region) -> RateQuote:
        return RateQuote(None, RateStatus.PENDING, "AWS Pricing Calculator API",
                         "AWS pricing adapter not implemented yet.")

    def get_model_conversion(self, model, serving_mode):
        return None, "AWS pricing adapter does not provide model conversions."


# =============================================================================
# PART 3  INPUTS
# =============================================================================

@dataclass
class ProcessingComponent:
    """One Databricks data-processing workload (streaming or batch).

    `dbu_per_hour` optionally fixes compute intensity per scenario for this component,
    for example {"EXPECTED": 1.0, "HIGH": 1.5}. When set it takes priority over both
    historical calibration and calculator defaults, so a presented estimate stays
    reproducible. `dbu_per_hour_basis` and `dbu_per_hour_evidence` say where it came from.
    """
    component_id: str
    name: str
    workload_type: str                       # one of WORKLOAD_TYPES
    quantity: int = 1                        # number of identical copies
    pattern: str = "TBD"                     # CONTINUOUS, SCHEDULED, AS_NEEDED, ...
    runtime_hours_low: Optional[float] = None       # per run (batch only)
    runtime_hours_expected: Optional[float] = None
    runtime_hours_high: Optional[float] = None
    runs_per_month: Optional[float] = None   # confirmed frequency; None = unconfirmed
    dbu_per_hour: Optional[Dict[str, float]] = None
    dbu_per_hour_basis: str = ""
    dbu_per_hour_evidence: str = Evidence.PLANNING_ASSUMPTION
    requires_gpu: bool = False
    requires_custom_runtime: bool = False
    requires_custom_networking: bool = False
    declarative_pipeline_preferred: bool = False
    streaming_mode: str = "UNCONFIRMED"      # TRUE_CONTINUOUS_LOW_LATENCY, INCREMENTAL_AVAILABLE_NOW, UNCONFIRMED
    latency_requirement: str = "UNCONFIRMED" # SECONDS, MINUTES_OR_MORE, UNCONFIRMED
    evidence: str = ""


@dataclass
class SqlReporting:
    """Dashboard and ad hoc SQL usage."""
    component_id: str
    name: str
    concurrent_users: int
    working_days_per_month: int = 22
    total_users: Optional[int] = None
    evidence: str = ""


@dataclass
class DataTransfer:
    """Inbound data movement priced with AWS DataSync."""
    daily_gb_low: Optional[float] = None
    daily_gb_expected: Optional[float] = None
    daily_gb_high: Optional[float] = None
    transfer_days_per_month: int = 22
    initial_transfer_gb: Optional[float] = None   # one-time migration; None = not modeled
    evidence: str = ""


@dataclass
class AwsStorage:
    """S3 storage, S3 requests, and KMS encryption for the workload's data."""
    retained_tb: Optional[float] = None
    files_per_day: Optional[float] = None
    encrypted_files_per_day: float = 0.0
    kms_keys: float = 0.0
    days_per_month: int = 30
    s3_write_requests_per_file: Optional[float] = 1.0   # assumption unless confirmed
    s3_read_requests_per_file: Optional[float] = None   # None = read pattern unknown -> PENDING
    kms_requests_per_encrypted_file: Optional[float] = 1.0
    request_assumptions_confirmed: bool = False
    evidence: str = ""


@dataclass
class ModelEndpoint:
    """One recurring model-serving call pattern billed per token."""
    component_id: str
    model: str
    role: str
    calls_per_day: float
    input_tokens_low: Optional[float] = None      # per call
    input_tokens_expected: Optional[float] = None
    input_tokens_high: Optional[float] = None
    output_tokens_low: Optional[float] = None
    output_tokens_expected: Optional[float] = None
    output_tokens_high: Optional[float] = None
    serving_mode: str = "PAY_PER_TOKEN"
    evidence: str = ""


@dataclass
class OneTimeModelJob:
    """A one-time token workload, such as initial corpus indexing."""
    component_id: str
    model: str
    description: str
    input_tokens_low: Optional[float] = None      # total, not per call
    input_tokens_high: Optional[float] = None
    output_tokens_low: Optional[float] = None
    output_tokens_high: Optional[float] = None
    api_calls: Optional[float] = None
    serving_mode: str = "PAY_PER_TOKEN"


@dataclass
class PlanningAssumptions:
    """Calculator defaults used when the team has not confirmed a value.

    Every use of these values is labeled PLANNING_ASSUMPTION in the output.
    Override per request when better evidence exists.
    """
    continuous_hours_per_month: float = 730.0     # 365 days x 24 hours / 12 months
    continuous_dbu_per_hour: Dict[str, float] = field(
        default_factory=lambda: {"LOW": 0.5, "EXPECTED": 1.0, "HIGH": 1.5, "STRESS": 2.0})
    batch_dbu_per_hour: float = 1.0
    unconfirmed_event_runs_per_month: Dict[str, float] = field(
        default_factory=lambda: {"LOW": 0, "EXPECTED": 1, "HIGH": 1, "STRESS": 4})
    sql_dbu_per_hour_per_band: float = 4.0
    sql_active_hours_per_day: Dict[str, float] = field(
        default_factory=lambda: {"LOW": 0.5, "EXPECTED": 1.0, "HIGH": 2.0, "STRESS": 4.0})
    sql_concurrency_factor: Dict[str, float] = field(
        default_factory=lambda: {"LOW": 0.5, "EXPECTED": 1.0, "HIGH": 1.5, "STRESS": 2.0})
    sql_users_per_capacity_band: int = 10
    model_stress_call_multiplier: float = 1.25
    min_calibration_peers: int = 3


@dataclass
class EstimateRequest:
    """Everything the calculator needs for one estimate. Every section is optional;
    the calculator only runs the engines whose inputs are present.

    `calibration_allowed=False` freezes the estimate: historical calibration is ignored
    even if supplied. Use it for estimates that have already been presented.
    """
    use_case_id: str
    use_case_name: str
    scenarios: List[str] = field(default_factory=lambda: ["LOW", "EXPECTED", "HIGH"])
    region: str = "US_EAST_1"
    processing: List[ProcessingComponent] = field(default_factory=list)
    sql: Optional[SqlReporting] = None
    transfer: Optional[DataTransfer] = None
    storage: Optional[AwsStorage] = None
    model_endpoints: List[ModelEndpoint] = field(default_factory=list)
    model_days_per_month: int = 30
    one_time_model_jobs: List[OneTimeModelJob] = field(default_factory=list)
    assumptions: PlanningAssumptions = field(default_factory=PlanningAssumptions)
    calibration_allowed: bool = True
    scope_included: List[str] = field(default_factory=list)
    scope_excluded: List[str] = field(default_factory=list)
    notes: List[str] = field(default_factory=list)
    metadata: Dict[str, Any] = field(default_factory=dict)

    # ---- serialization (lets an agent, a form, or a JSON file create a request) ----
    def to_dict(self) -> Dict[str, Any]:
        return asdict(self)

    def to_json(self, indent: int = 2) -> str:
        return json.dumps(self.to_dict(), indent=indent)

    @classmethod
    def from_dict(cls, data: Dict[str, Any]) -> "EstimateRequest":
        if not isinstance(data, dict):
            raise ValueError(f"Request must be a JSON object, got {type(data).__name__}.")
        d = {k: v for k, v in data.items() if not k.startswith("_")}
        _reject_unknown(cls, d, "request")
        # null and missing lists both mean "none"; a non-list is an input error.
        for key, typ in (("processing", ProcessingComponent), ("model_endpoints", ModelEndpoint),
                         ("one_time_model_jobs", OneTimeModelJob)):
            items = d.get(key)
            if items is None:
                items = []
            if not isinstance(items, list):
                raise ValueError(f"{key} must be a list (got {type(items).__name__}).")
            d[key] = [_build(typ, x, f"{key}[{n}]") for n, x in enumerate(items)]
        for key in ("scenarios", "scope_included", "scope_excluded", "notes"):
            if key in d and d[key] is None:
                d.pop(key)
            elif key in d and not isinstance(d[key], list):
                raise ValueError(f"{key} must be a list (got {d[key]!r}).")
        if "metadata" in d and d["metadata"] is None:
            d.pop("metadata")
        for key, typ in (("sql", SqlReporting), ("transfer", DataTransfer), ("storage", AwsStorage)):
            if d.get(key) is not None:
                d[key] = _build(typ, d[key], key)
        d["assumptions"] = _build_assumptions(d.get("assumptions"))
        _require_strings(cls, d, "request")
        return cls(**d)

    @classmethod
    def from_json(cls, text: str) -> "EstimateRequest":
        try:
            data = json.loads(text)
        except json.JSONDecodeError as e:
            raise ValueError(f"Not valid JSON: {e.msg} at line {e.lineno}, column {e.colno}.") from None
        return cls.from_dict(data)


def _reject_unknown(typ, data: Dict[str, Any], label: str) -> None:
    allowed = {f.name for f in fields(typ)}
    unknown = [k for k in data if k not in allowed and not k.startswith("_")]
    if unknown:
        raise ValueError(f"Unknown field(s) in {label}: {unknown}")


def _required_fields(typ) -> List[str]:
    from dataclasses import MISSING
    return [f.name for f in fields(typ) if f.default is MISSING and f.default_factory is MISSING]


def _require_strings(typ, data: Dict[str, Any], label: str) -> None:
    missing = [k for k in _required_fields(typ) if data.get(k) is None]
    if missing:
        raise ValueError(f"Missing required field(s) in {label}: {missing}")


def _build(typ, data: Any, label: Optional[str] = None):
    label = label or typ.__name__
    if not isinstance(data, dict):
        raise ValueError(f"{label} must be a JSON object (got {type(data).__name__}).")
    clean = {k: v for k, v in data.items() if not k.startswith("_")}
    _reject_unknown(typ, clean, label)
    _require_strings(typ, clean, label)
    return typ(**clean)


def _build_assumptions(overrides: Any) -> "PlanningAssumptions":
    """Apply optional overrides to the calculator defaults. Scenario maps are merged, so
    {"batch_dbu_per_hour": 2.0} or {"sql_active_hours_per_day": {"HIGH": 3}} both work.
    A scenario map cannot be replaced by a single number, and vice versa."""
    base = PlanningAssumptions()
    if overrides is None:
        return base
    if not isinstance(overrides, dict):
        raise ValueError(f"assumptions must be a JSON object (got {type(overrides).__name__}).")
    for k, v in overrides.items():
        if k.startswith("_"):
            continue
        if not hasattr(base, k):
            raise ValueError(f"Unknown planning assumption: {k}")
        current = getattr(base, k)
        if isinstance(current, dict):
            if not isinstance(v, dict):
                raise ValueError(f"assumptions.{k} must be a scenario map such as "
                                 f'{{"EXPECTED": 1.0, "HIGH": 1.5}} (got {v!r}).')
            setattr(base, k, {**current, **v})
        else:
            if isinstance(v, (dict, list)):
                raise ValueError(f"assumptions.{k} must be a single number (got {v!r}).")
            setattr(base, k, v)
    return base


# =============================================================================
# PART 4  VALIDATION
# =============================================================================

def _type_text(f_) -> str:
    return f_.type if isinstance(f_.type, str) else getattr(f_.type, "__name__", str(f_.type))


def _is_numeric_field(f_) -> bool:
    t = _type_text(f_)
    return ("float" in t or t in ("int", "Optional[int]")) and "Dict" not in t and "List" not in t and "Tuple" not in t


def _is_bool_field(f_) -> bool:
    return _type_text(f_) == "bool"


def _is_str_field(f_) -> bool:
    return _type_text(f_) == "str"


def validate_request(req: EstimateRequest) -> None:
    """Raise ValueError listing every problem found. Missing optional values are fine.
    Rejected: negative or non-finite numbers, numbers or true/false typed as text,
    unknown workload types, unknown scenarios, duplicate IDs, and invalid planning
    assumptions (wrong shape, missing scenario, negative value, zero users per band)."""
    errors: List[str] = []

    def nonneg(label, value):
        if value is None:
            return
        if isinstance(value, bool) or not isinstance(value, (int, float)) or value < 0 or not math.isfinite(value):
            errors.append(f"{label} must be a non-negative number (got {value!r})")

    def check_numeric_fields(obj, label):
        """Every field declared as a number must hold a number. Text such as "30" is
        rejected with a clear message instead of failing later inside the math."""
        for f_ in fields(obj):
            if _is_numeric_field(f_):
                nonneg(f"{label}.{f_.name}", getattr(obj, f_.name))
            elif _is_bool_field(f_) and not isinstance(getattr(obj, f_.name), bool):
                errors.append(f"{label}.{f_.name} must be true or false (got {getattr(obj, f_.name)!r})")
            elif _is_str_field(f_) and not isinstance(getattr(obj, f_.name), str):
                errors.append(f"{label}.{f_.name} must be text (got {getattr(obj, f_.name)!r})")

    bad = [s for s in req.scenarios if s not in SCENARIOS_ALL]
    if bad or not req.scenarios:
        errors.append(f"scenarios must be a non-empty subset of {SCENARIOS_ALL} (got {req.scenarios})")

    ids: List[str] = []
    for c in req.processing:
        ids.append(c.component_id)
        if c.workload_type not in WORKLOAD_TYPES:
            errors.append(f"{c.component_id}: workload_type must be one of {WORKLOAD_TYPES}")
        check_numeric_fields(c, c.component_id)
        if c.dbu_per_hour is not None:
            for k, v in c.dbu_per_hour.items():
                if k not in SCENARIOS_ALL:
                    errors.append(f"{c.component_id}.dbu_per_hour has unknown scenario {k!r}")
                nonneg(f"{c.component_id}.dbu_per_hour[{k}]", v)
        if c.dbu_per_hour_evidence not in Evidence.ALL:
            errors.append(f"{c.component_id}.dbu_per_hour_evidence must be one of {Evidence.ALL}")
    if req.sql:
        ids.append(req.sql.component_id)
        check_numeric_fields(req.sql, "sql")
    if req.transfer:
        check_numeric_fields(req.transfer, "transfer")
    if req.storage:
        check_numeric_fields(req.storage, "storage")
    for e in req.model_endpoints:
        ids.append(e.component_id)
        check_numeric_fields(e, e.component_id)
    for j in req.one_time_model_jobs:
        ids.append(j.component_id)
        check_numeric_fields(j, j.component_id)
    nonneg("model_days_per_month", req.model_days_per_month)

    a = req.assumptions
    if not isinstance(a, PlanningAssumptions):
        errors.append("assumptions must be a PlanningAssumptions object")
    else:
        for f_ in fields(a):
            v = getattr(a, f_.name)
            if isinstance(v, dict):
                for sc in SCENARIOS_ALL:
                    if sc not in v:
                        errors.append(f"assumptions.{f_.name} is missing scenario {sc}")
                for k, x in v.items():
                    if k not in SCENARIOS_ALL:
                        errors.append(f"assumptions.{f_.name} has unknown scenario {k!r}")
                    nonneg(f"assumptions.{f_.name}[{k}]", x)
            else:
                nonneg(f"assumptions.{f_.name}", v)
        if isinstance(a.sql_users_per_capacity_band, (int, float)) and a.sql_users_per_capacity_band <= 0:
            errors.append("assumptions.sql_users_per_capacity_band must be greater than zero")
    dupes = sorted({i for i in ids if ids.count(i) > 1})
    if dupes:
        errors.append(f"Duplicate component IDs: {dupes}")
    if errors:
        raise ValueError("Invalid estimate request:\n  - " + "\n  - ".join(errors))


# =============================================================================
# PART 5  COMPUTE SELECTION
# =============================================================================

@dataclass(frozen=True)
class ComputeOption:
    name: str
    workload_types: Tuple[str, ...]
    base_score: int
    sku: Optional[str]      # None = cost inputs still required (not priced by this calculator yet)
    verified: bool


COMPUTE_OPTIONS: Tuple[ComputeOption, ...] = (
    ComputeOption("JOBS_SERVERLESS", ("CONTINUOUS_STREAMING", "SCHEDULED_BATCH", "EVENT_DRIVEN_BATCH",
                                      "ML_TRAINING", "BATCH_SCORING"), 70, "ENTERPRISE_JOBS_SERVERLESS", True),
    ComputeOption("CLASSIC_JOBS_COMPUTE", ("CONTINUOUS_STREAMING", "SCHEDULED_BATCH", "EVENT_DRIVEN_BATCH",
                                           "ML_TRAINING", "BATCH_SCORING"), 45, None, True),
    ComputeOption("SERVERLESS_PIPELINE", ("CONTINUOUS_STREAMING", "SCHEDULED_BATCH"), 55, None, False),
    ComputeOption("GPU_JOBS_COMPUTE", ("ML_TRAINING", "BATCH_SCORING"), 35, None, False),
)


@dataclass
class ComputeDecision:
    component_id: str
    selected: str
    alternative: Optional[str]
    score: Optional[int]
    confidence: str
    status: str
    sku: Optional[str]
    eligible: List[str]
    streaming_decision: str = "NOT_APPLICABLE"


def recommend_compute(c: ProcessingComponent) -> ComputeDecision:
    """Choose the Databricks compute option for one processing component. Rule-based and
    deterministic: the same component always gets the same decision.

    Streaming rules (in order):
      1. Custom runtime or networking  -> CLASSIC_JOBS_COMPUTE (DBU plus AWS cost inputs required)
      2. Low latency or declarative    -> SERVERLESS_PIPELINE (pipeline rate required)
      3. Incremental / minutes latency -> JOBS_SERVERLESS
      4. Unconfirmed                   -> JOBS_SERVERLESS as a visible pricing proxy
    Other workloads are scored against COMPUTE_OPTIONS; highest score wins, ties by name.
    """
    cid = c.component_id
    if c.workload_type == "CONTINUOUS_STREAMING":
        all_three = ["SERVERLESS_PIPELINE", "JOBS_SERVERLESS", "CLASSIC_JOBS_COMPUTE"]
        if c.requires_custom_runtime or c.requires_custom_networking:
            return ComputeDecision(cid, "CLASSIC_JOBS_COMPUTE", "SERVERLESS_PIPELINE", 90, "MEDIUM",
                                   "CUSTOM_REQUIREMENT_COST_INPUTS_REQUIRED", None, all_three, "CUSTOM_REQUIREMENTS")
        if (c.streaming_mode == "TRUE_CONTINUOUS_LOW_LATENCY" or c.latency_requirement == "SECONDS"
                or c.declarative_pipeline_preferred):
            return ComputeDecision(cid, "SERVERLESS_PIPELINE", "JOBS_SERVERLESS", 90, "HIGH",
                                   "PIPELINE_RATE_REQUIRED", None, all_three, "TRUE_CONTINUOUS_LOW_LATENCY")
        if c.streaming_mode == "INCREMENTAL_AVAILABLE_NOW" or c.latency_requirement == "MINUTES_OR_MORE":
            return ComputeDecision(cid, "JOBS_SERVERLESS", "SERVERLESS_PIPELINE", 90, "HIGH",
                                   "COST_MODEL_READY", "ENTERPRISE_JOBS_SERVERLESS", all_three,
                                   "INCREMENTAL_AVAILABLE_NOW")
        return ComputeDecision(cid, "JOBS_SERVERLESS", "SERVERLESS_PIPELINE", 70, "MEDIUM",
                               "PRICING_PROXY_PENDING_STREAMING_CLASSIFICATION", "ENTERPRISE_JOBS_SERVERLESS",
                               all_three, "UNCONFIRMED")

    scored = []
    custom = c.requires_custom_runtime or c.requires_custom_networking
    for o in COMPUTE_OPTIONS:
        if c.workload_type not in o.workload_types:
            continue
        score = o.base_score
        if o.name == "JOBS_SERVERLESS":
            if c.pattern in ("CONTINUOUS", "SCHEDULED", "AS_NEEDED"):
                score += 15
            if custom:
                score -= 45
            if c.requires_gpu:
                score -= 40
        elif o.name == "CLASSIC_JOBS_COMPUTE":
            score += 45 if custom else -15
        elif o.name == "SERVERLESS_PIPELINE":
            score += 35 if c.declarative_pipeline_preferred else -20
        elif o.name == "GPU_JOBS_COMPUTE":
            score += 50 if c.requires_gpu else -50
        scored.append((score, o))
    if not scored:
        return ComputeDecision(cid, "ARCHITECTURE_REVIEW_REQUIRED", None, None, "LOW", "NO_ELIGIBLE_OPTION", None, [])
    scored.sort(key=lambda x: (-x[0], x[1].name))
    best_score, best = scored[0]
    confidence = "HIGH" if best_score >= 85 and best.verified else ("MEDIUM" if best_score >= 60 else "LOW")
    status = "COST_MODEL_READY" if best.sku else "RECOMMENDATION_READY_COST_INPUTS_REQUIRED"
    return ComputeDecision(cid, best.name, scored[1][1].name if len(scored) > 1 else None, best_score,
                           confidence, status, best.sku, [o.name for _, o in scored])


# =============================================================================
# PART 6  ENGINES
# Each engine turns one section of the request into LineItems. Engines never total.
# =============================================================================

@dataclass
class LineItem:
    scenario: str
    component_id: str
    engine: str
    description: str
    quantity: Optional[float]
    unit: str
    rate: Optional[float]
    rate_status: str
    rate_source: str
    cost_usd: Optional[float]
    recurrence: str
    treatment: str
    evidence: str
    basis: str
    formula: str
    warnings: List[str] = field(default_factory=list)


@dataclass
class CalibrationData:
    """Optional historical reference points from comparable workloads.

    Percentile tuples are (p25, p50, p75). Build with calibrate_from_system_tables()
    inside Databricks, or leave as None to use planning assumptions only.
    """
    continuous_peers: int = 0
    continuous_monthly_dbu: Tuple[Optional[float], Optional[float], Optional[float]] = (None, None, None)
    batch_peers: int = 0
    batch_dbu_per_hour: Tuple[Optional[float], Optional[float], Optional[float]] = (None, None, None)
    sql_peers: int = 0
    sql_monthly_dbu: Tuple[Optional[float], Optional[float], Optional[float]] = (None, None, None)
    ten_concurrent_users_validated: Optional[bool] = None
    peak_concurrent_statements: Optional[int] = None
    source: str = ""


def _fmt(x: float) -> str:
    """Readable number for formulas: no scientific notation."""
    if x == int(x):
        return f"{int(x):,}"
    return f"{x:,.4f}".rstrip("0").rstrip(".")


def _price(scenario, component_id, engine, description, quantity, unit, provider_name, sku, region,
           pricing: PricingProvider, recurrence, evidence, basis, formula_prefix, extra_warnings=None) -> LineItem:
    """Shared pricing step: quantity x exact rate. Missing quantity or rate -> PENDING."""
    warnings = list(extra_warnings or [])
    if quantity is None:
        return LineItem(scenario, component_id, engine, description, None, unit, None, RateStatus.PENDING, "",
                        None, recurrence, Treatment.PENDING, evidence, basis,
                        f"{formula_prefix}: quantity missing", warnings + ["Missing quantity remains pending, not zero."])
    quote = pricing.get_rate(provider_name, sku, unit, region)
    if quote.warning:
        warnings.append(quote.warning)
    if not quote.usable:
        return LineItem(scenario, component_id, engine, description, quantity, unit, None, quote.status,
                        quote.source, None, recurrence, Treatment.PENDING, evidence, basis,
                        f"{formula_prefix}: rate pending", warnings)
    cost = quantity * quote.rate
    return LineItem(scenario, component_id, engine, description, quantity, unit, quote.rate, quote.status,
                    quote.source, cost, recurrence, Treatment.INCLUDED, evidence, basis,
                    f"{formula_prefix} = {_fmt(quantity)} {unit} x ${quote.rate:g}/{unit} = ${cost:,.2f}", warnings)


def _pending(scenario, component_id, engine, description, unit, recurrence, basis, reason) -> LineItem:
    return LineItem(scenario, component_id, engine, description, None, unit, None, RateStatus.PENDING, "", None,
                    recurrence, Treatment.PENDING, Evidence.PLANNING_ASSUMPTION, basis, reason, [reason])


def _by_scenario(sc, low, expected, high):
    return {"LOW": low, "EXPECTED": expected, "HIGH": high, "STRESS": high}[sc]


def _calibrated(values, peers, sc, minimum):
    if values is None or peers < minimum:
        return None
    return values[SCENARIO_PERCENTILE_INDEX[sc]]


# ---- 6.1 Data processing ----------------------------------------------------------------

def engine_data_processing(req: EstimateRequest, pricing: PricingProvider,
                           calibration: Optional[CalibrationData]) -> Tuple[List[LineItem], List[ComputeDecision]]:
    """Databricks DBUs for streaming and batch processing components.

    Intensity priority for each component and scenario:
        1. component.dbu_per_hour (fixed by the team or locked from a presented estimate)
        2. historical calibration (only if supplied, allowed, and >= min peers)
        3. calculator planning default
    Continuous: 730 hours x DBU/hour (or calibrated monthly DBUs).
    Batch:      runs/month x runtime/run x DBU/hour. Unconfirmed event-driven frequency
                uses the planning default number of runs and is labeled as an assumption.
    """
    a = req.assumptions
    items: List[LineItem] = []
    decisions = [recommend_compute(c) for c in req.processing]
    minimum = a.min_calibration_peers
    for c, d in zip(req.processing, decisions):
        for sc in req.scenarios:
            desc = f"{c.name} ({d.selected})"
            if d.sku is None:
                items.append(_pending(sc, c.component_id, "DATA_PROCESSING", desc, "DBU", Recurrence.MONTHLY,
                                      d.status, f"{d.selected} selected; cost inputs required before pricing."))
                continue
            fixed = (c.dbu_per_hour or {}).get(sc)

            if c.workload_type == "CONTINUOUS_STREAMING":
                hours = a.continuous_hours_per_month
                hist = _calibrated(calibration.continuous_monthly_dbu if calibration else None,
                                   calibration.continuous_peers if calibration else 0, sc, minimum)
                if fixed is not None:
                    dbu, ev = hours * fixed * c.quantity, c.dbu_per_hour_evidence
                    basis = c.dbu_per_hour_basis or "TEAM_FIXED_DBU_PER_HOUR"
                    formula = f"{_fmt(hours)} h x {_fmt(fixed)} DBU/h x {c.quantity}"
                elif hist is not None:
                    dbu, ev, basis = hist * c.quantity, Evidence.CONFIRMED, "HISTORICALLY_CALIBRATED"
                    formula = f"calibrated {_fmt(hist)} DBU/month x {c.quantity}"
                else:
                    rate_h = a.continuous_dbu_per_hour[sc]
                    dbu, ev = hours * rate_h * c.quantity, Evidence.PLANNING_ASSUMPTION
                    basis = "PLANNING_DEFAULT_DBU_PER_HOUR"
                    formula = f"{_fmt(hours)} h x {_fmt(rate_h)} DBU/h x {c.quantity}"
                if d.streaming_decision == "UNCONFIRMED":
                    basis += " | JOBS_SERVERLESS_PRICING_PROXY_PENDING_STREAMING_CLASSIFICATION"
                items.append(_price(sc, c.component_id, "DATA_PROCESSING", desc, dbu, "DBU", "DATABRICKS",
                                    d.sku, req.region, pricing, Recurrence.MONTHLY, ev, basis, formula))
                continue

            # ---- Batch workloads ----
            runtime = _by_scenario(sc, c.runtime_hours_low, c.runtime_hours_expected, c.runtime_hours_high)
            if c.runs_per_month is not None:
                runs, runs_ev = c.runs_per_month, Evidence.CONFIRMED
            elif c.workload_type == "EVENT_DRIVEN_BATCH":
                runs, runs_ev = a.unconfirmed_event_runs_per_month[sc], Evidence.PLANNING_ASSUMPTION
            else:
                runs, runs_ev = None, Evidence.PLANNING_ASSUMPTION
            if runtime is None or runs is None:
                missing = "runtime per run" if runtime is None else "runs per month"
                items.append(_pending(sc, c.component_id, "DATA_PROCESSING", desc, "DBU", Recurrence.MONTHLY,
                                      "INPUT_REQUIRED", f"{c.component_id}: {missing} is required."))
                continue
            hist = _calibrated(calibration.batch_dbu_per_hour if calibration else None,
                               calibration.batch_peers if calibration else 0, sc, minimum)
            if fixed is not None:
                dbu_per_hour, rate_ev = fixed, c.dbu_per_hour_evidence
                rate_basis = c.dbu_per_hour_basis or "TEAM_FIXED_DBU_PER_HOUR"
            elif hist is not None:
                dbu_per_hour, rate_ev, rate_basis = hist, Evidence.CONFIRMED, "HISTORICALLY_CALIBRATED_DBU_PER_HOUR"
            else:
                dbu_per_hour, rate_ev, rate_basis = a.batch_dbu_per_hour, Evidence.PLANNING_ASSUMPTION, "PLANNING_DEFAULT_DBU_PER_HOUR"
            dbu = runs * runtime * dbu_per_hour * c.quantity
            basis = "NO_RUN_MODELED" if runs == 0 else rate_basis
            if runs_ev == Evidence.PLANNING_ASSUMPTION and runs > 0:
                basis += " | RUN_FREQUENCY_UNCONFIRMED"
            # Weakest evidence wins: frequency and intensity must both be confirmed.
            ev = Evidence.CONFIRMED if (runs_ev == Evidence.CONFIRMED and rate_ev == Evidence.CONFIRMED) else Evidence.PLANNING_ASSUMPTION
            warn = (["No run modeled in this scenario; this is not a forecast of zero cost."] if runs == 0 else [])
            items.append(_price(sc, c.component_id, "DATA_PROCESSING", desc, dbu, "DBU", "DATABRICKS", d.sku,
                                req.region, pricing, Recurrence.MONTHLY, ev, basis,
                                f"{_fmt(runs)} runs x {_fmt(runtime)} h x {_fmt(dbu_per_hour)} DBU/h x {c.quantity}", warn))
    return items, decisions


# ---- 6.2 SQL reporting -------------------------------------------------------------------

def engine_sql(req: EstimateRequest, pricing: PricingProvider,
               calibration: Optional[CalibrationData]) -> List[LineItem]:
    """SQL Pro DBUs for reporting.

    Planning formula: active hours/day x working days x DBU/hour per band x capacity bands,
    where modeled users = ceil(concurrent users x scenario factor) and
    bands = ceil(modeled users / users per band).
    Historical values replace the formula only when concurrency is validated.
    """
    s, a = req.sql, req.assumptions
    if s is None:
        return []
    items = []
    for sc in req.scenarios:
        users = max(1, math.ceil(s.concurrent_users * a.sql_concurrency_factor[sc]))
        bands = max(1, math.ceil(users / a.sql_users_per_capacity_band))
        hist = _calibrated(calibration.sql_monthly_dbu if calibration else None,
                           calibration.sql_peers if calibration else 0, sc, a.min_calibration_peers)
        if hist is not None and calibration and calibration.ten_concurrent_users_validated is True:
            dbu, ev, basis = hist, Evidence.CONFIRMED, "HISTORICALLY_CALIBRATED_CONCURRENCY_VALIDATED"
            formula = f"calibrated {_fmt(hist)} DBU/month"
        else:
            hours = a.sql_active_hours_per_day[sc]
            dbu = hours * s.working_days_per_month * a.sql_dbu_per_hour_per_band * bands
            ev, basis = Evidence.PLANNING_ASSUMPTION, "CONCURRENCY_AWARE_PLANNING_DEFAULT"
            formula = (f"{_fmt(hours)} h/day x {s.working_days_per_month} days x {_fmt(a.sql_dbu_per_hour_per_band)} DBU/h"
                       f" x {bands} band(s) [{users} modeled users]")
        items.append(_price(sc, s.component_id, "SQL_REPORTING", f"{s.name} (SQL_PRO)", dbu, "DBU", "DATABRICKS",
                            "SQL_PRO", req.region, pricing, Recurrence.MONTHLY, ev, basis, formula,
                            ["SQL capacity bands are a planning assumption, not a SQL Pro capacity guarantee."]))
    return items


# ---- 6.3 Data transfer -------------------------------------------------------------------

def engine_data_transfer(req: EstimateRequest, pricing: PricingProvider) -> List[LineItem]:
    """AWS DataSync: recurring daily GB x transfer days, plus an optional one-time migration."""
    t = req.transfer
    if t is None:
        return []
    items = []
    for sc in req.scenarios:
        daily = _by_scenario(sc, t.daily_gb_low, t.daily_gb_expected, t.daily_gb_high)
        gb = None if daily is None else daily * t.transfer_days_per_month
        items.append(_price(sc, "TRANSFER-RECURRING", "DATA_TRANSFER", "Recurring AWS DataSync transfer", gb, "GB",
                            "AWS", "DataSync-Bytes", req.region, pricing, Recurrence.MONTHLY, Evidence.CONFIRMED,
                            "TEAM_SUPPLIED_DAILY_VOLUME",
                            "daily volume" if daily is None else f"{_fmt(daily)} GB/day x {t.transfer_days_per_month} days"))
        if t.initial_transfer_gb is not None:
            items.append(_price(sc, "TRANSFER-MIGRATION", "DATA_TRANSFER", "One-time migration via AWS DataSync",
                                t.initial_transfer_gb, "GB", "AWS", "DataSync-Bytes", req.region, pricing,
                                Recurrence.ONE_TIME, Evidence.CONFIRMED, "TEAM_SUPPLIED_MIGRATION_VOLUME",
                                "one-time migration volume"))
    return items


# ---- 6.4 AWS storage and encryption ------------------------------------------------------

def engine_aws_storage(req: EstimateRequest, pricing: PricingProvider) -> List[LineItem]:
    """S3 storage, S3 write and read requests, KMS keys, and KMS requests.

    Storage is the same in every scenario (retained volume is a team-supplied value).
    Read requests and decrypt-on-read stay PENDING until the read pattern is known.
    """
    s = req.storage
    if s is None:
        return []
    items = []
    req_ev = Evidence.CONFIRMED if s.request_assumptions_confirmed else Evidence.PLANNING_ASSUMPTION
    for sc in req.scenarios:
        gb = None if s.retained_tb is None else s.retained_tb * 1000.0
        items.append(_price(sc, "S3-STORAGE", "AWS_STORAGE", "S3 Standard retained storage", gb, "GB_MONTH", "AWS",
                            "TimedStorage-ByteHrs", req.region, pricing, Recurrence.MONTHLY, Evidence.CONFIRMED,
                            "TEAM_SUPPLIED_RETAINED_STORAGE", f"{s.retained_tb} TB x 1,000 GB"))
        files = None if s.files_per_day is None else s.files_per_day * s.days_per_month
        writes = None if files is None or s.s3_write_requests_per_file is None else files * s.s3_write_requests_per_file / 1000
        items.append(_price(sc, "S3-WRITE-REQUESTS", "AWS_STORAGE", "S3 write/list requests (Tier 1)", writes,
                            "REQUEST_1000", "AWS", "Requests-Tier1", req.region, pricing, Recurrence.MONTHLY, req_ev,
                            "FILES_X_WRITES_PER_FILE",
                            f"{s.files_per_day} files/day x {s.days_per_month} days x {s.s3_write_requests_per_file} write/file / 1,000"))
        if s.s3_read_requests_per_file is None:
            items.append(_pending(sc, "S3-READ-REQUESTS", "AWS_STORAGE", "S3 read requests (Tier 2)", "REQUEST_1000",
                                  Recurrence.MONTHLY, "READ_PATTERN_REQUIRED",
                                  "S3 read frequency not supplied; pending, not zero."))
        else:
            reads = None if files is None else files * s.s3_read_requests_per_file / 1000
            items.append(_price(sc, "S3-READ-REQUESTS", "AWS_STORAGE", "S3 read requests (Tier 2)", reads,
                                "REQUEST_1000", "AWS", "Requests-Tier2", req.region, pricing, Recurrence.MONTHLY,
                                req_ev, "FILES_X_READS_PER_FILE",
                                f"{s.files_per_day} files/day x {s.days_per_month} days x {s.s3_read_requests_per_file} reads/file / 1,000"))
        if s.kms_keys:
            items.append(_price(sc, "KMS-KEYS", "AWS_STORAGE", "KMS customer-managed keys", s.kms_keys, "KEY_MONTH",
                                "AWS", "KMS-Keys", req.region, pricing, Recurrence.MONTHLY, Evidence.CONFIRMED,
                                "TEAM_SUPPLIED_KEY_COUNT", "key count"))
        if s.encrypted_files_per_day:
            enc = s.encrypted_files_per_day * s.days_per_month
            kms_req = None if s.kms_requests_per_encrypted_file is None else enc * s.kms_requests_per_encrypted_file / 10000
            items.append(_price(sc, "KMS-ENCRYPT-REQUESTS", "AWS_STORAGE", "KMS encryption requests", kms_req,
                                "REQUEST_10000", "AWS", "KMS-Requests", req.region, pricing, Recurrence.MONTHLY,
                                req_ev, "ENCRYPTED_FILES_X_REQUESTS_PER_FILE",
                                f"{_fmt(s.encrypted_files_per_day)} files/day x {s.days_per_month} days x "
                                f"{s.kms_requests_per_encrypted_file} request/file / 10,000"))
            if s.s3_read_requests_per_file is None:
                items.append(_pending(sc, "KMS-DECRYPT-REQUESTS", "AWS_STORAGE", "KMS decrypt requests on read",
                                      "REQUEST_10000", Recurrence.MONTHLY, "READ_PATTERN_REQUIRED",
                                      "KMS decrypt-on-read depends on read frequency; pending, not zero."))
            else:
                dec = enc * s.s3_read_requests_per_file * (s.kms_requests_per_encrypted_file or 0) / 10000
                items.append(_price(sc, "KMS-DECRYPT-REQUESTS", "AWS_STORAGE", "KMS decrypt requests on read", dec,
                                    "REQUEST_10000", "AWS", "KMS-Requests", req.region, pricing, Recurrence.MONTHLY,
                                    req_ev, "ENCRYPTED_READS_X_REQUESTS", "encrypted reads / 10,000"))
    return items


# ---- 6.5 Model API (pay per token) -------------------------------------------------------

def _token_value(sc, low, expected, high):
    """Return (tokens, evidence, basis). Expected falls back to the midpoint of a supplied
    range and is labeled; it is never silently invented. STRESS uses HIGH."""
    if sc == "EXPECTED":
        if expected is not None:
            return float(expected), Evidence.CONFIRMED, "TEAM_SUPPLIED_EXPECTED"
        if low is not None and high is not None:
            return (low + high) / 2.0, Evidence.RANGE_DERIVED, "MIDPOINT_OF_SUPPLIED_RANGE"
        return None, Evidence.PLANNING_ASSUMPTION, "EXPECTED_TOKENS_REQUIRED"
    value = low if sc == "LOW" else high
    return (None if value is None else float(value)), Evidence.RANGE_DERIVED, ("SUPPLIED_LOW" if sc == "LOW" else "SUPPLIED_HIGH")


def price_tokens(scenario, component_id, description, model, serving_mode, input_tokens, output_tokens,
                 region, pricing: PricingProvider, recurrence, evidence, basis, cache_tokens: float = 0.0) -> LineItem:
    """tokens / 1,000,000 x model DBUs per 1M tokens = DBUs; DBUs x account USD/DBU = cost."""
    if serving_mode != "PAY_PER_TOKEN":
        return _pending(scenario, component_id, "MODEL_API", description, "DBU", recurrence, basis,
                        f"{serving_mode} is not priced by the token formula.")
    if input_tokens is None or output_tokens is None:
        return _pending(scenario, component_id, "MODEL_API", description, "DBU", recurrence, basis,
                        "Token quantity missing; output is never inferred from input.")
    conv, warn = pricing.get_model_conversion(model, serving_mode)
    if conv is None:
        return _pending(scenario, component_id, "MODEL_API", description, "DBU", recurrence, basis, warn)
    if conv.input_dbu_per_million is None or conv.output_dbu_per_million is None or (
            cache_tokens and conv.cache_dbu_per_million is None):
        return _pending(scenario, component_id, "MODEL_API", description, "DBU", recurrence, basis,
                        f"Conversion for {model} is incomplete.")
    dbu = (input_tokens / 1e6 * conv.input_dbu_per_million
           + output_tokens / 1e6 * conv.output_dbu_per_million
           + cache_tokens / 1e6 * (conv.cache_dbu_per_million or 0.0))
    prefix = (f"{model}: {_fmt(input_tokens)} input tokens x {_fmt(conv.input_dbu_per_million)} + "
              f"{_fmt(output_tokens)} output tokens x {_fmt(conv.output_dbu_per_million)} DBU per 1M")
    return _price(scenario, component_id, "MODEL_API", description, dbu, "DBU", "DATABRICKS", conv.account_sku,
                  region, pricing, recurrence, evidence, basis, prefix)


def engine_model_api(req: EstimateRequest, pricing: PricingProvider) -> List[LineItem]:
    """Recurring endpoint calls and one-time token jobs (for example, corpus indexing)."""
    a, items = req.assumptions, []
    for sc in req.scenarios:
        tsc = "HIGH" if sc == "STRESS" else sc
        for e in req.model_endpoints:
            calls = e.calls_per_day * (a.model_stress_call_multiplier if sc == "STRESS" else 1.0)
            it, iev, ib = _token_value(tsc, e.input_tokens_low, e.input_tokens_expected, e.input_tokens_high)
            ot, oev, ob = _token_value(tsc, e.output_tokens_low, e.output_tokens_expected, e.output_tokens_high)
            monthly_calls = calls * req.model_days_per_month
            weakest = Evidence.PLANNING_ASSUMPTION if Evidence.PLANNING_ASSUMPTION in (iev, oev) else (
                Evidence.RANGE_DERIVED if Evidence.RANGE_DERIVED in (iev, oev) else Evidence.CONFIRMED)
            items.append(price_tokens(
                sc, e.component_id, f"{e.role} ({e.model})", e.model, e.serving_mode,
                None if it is None else monthly_calls * it, None if ot is None else monthly_calls * ot,
                req.region, pricing, Recurrence.MONTHLY, weakest,
                f"input={ib}; output={ob}; {_fmt(calls)} calls/day x {req.model_days_per_month} days"))
        for j in req.one_time_model_jobs:
            it, _, ib = _token_value(tsc, j.input_tokens_low, None, j.input_tokens_high)
            ot, _, ob = _token_value(tsc, j.output_tokens_low, None, j.output_tokens_high)
            items.append(price_tokens(sc, j.component_id, f"{j.description} ({j.model})", j.model, j.serving_mode,
                                      it, ot, req.region, pricing, Recurrence.ONE_TIME,
                                      Evidence.RANGE_DERIVED, f"input={ib}; output={ob}"))
    return items


def compare_models(endpoint: ModelEndpoint, models: List[str], days_per_month: int = 30,
                   region: str = "US_EAST_1", pricing: Optional[PricingProvider] = None) -> List[Dict[str, Any]]:
    """Price the same call pattern on alternative models. Alternatives are mutually
    exclusive and must never be summed."""
    pricing = pricing or RegistryPricingProvider()
    rows = []
    for m in models:
        row: Dict[str, Any] = {"model": m}
        for sc in ("LOW", "EXPECTED", "HIGH"):
            it, _, _ = _token_value(sc, endpoint.input_tokens_low, endpoint.input_tokens_expected, endpoint.input_tokens_high)
            ot, _, _ = _token_value(sc, endpoint.output_tokens_low, endpoint.output_tokens_expected, endpoint.output_tokens_high)
            monthly = endpoint.calls_per_day * days_per_month
            li = price_tokens(sc, endpoint.component_id, endpoint.role, m, endpoint.serving_mode,
                              None if it is None else monthly * it, None if ot is None else monthly * ot,
                              region, pricing, Recurrence.MONTHLY, Evidence.RANGE_DERIVED, "COMPARISON")
            row[f"{sc.lower()}_usd"] = li.cost_usd
        row["status"] = "PRICED" if all(row[k] is not None for k in ("low_usd", "expected_usd", "high_usd")) else "PENDING"
        rows.append(row)
    return rows


# =============================================================================
# PART 7  ORCHESTRATION
# =============================================================================

def estimate(req: EstimateRequest, pricing: Optional[PricingProvider] = None,
             calibration: Optional[CalibrationData] = None) -> "EstimateResult":
    """THE single entry point. Validate, run every applicable engine, roll up totals.

    Same request + same pricing + same calibration -> same result.
    """
    validate_request(req)
    pricing = pricing or RegistryPricingProvider()
    calibration_ignored = calibration is not None and not req.calibration_allowed
    if not req.calibration_allowed:
        calibration = None

    processing_items, decisions = engine_data_processing(req, pricing, calibration)
    items = (processing_items
             + engine_sql(req, pricing, calibration)
             + engine_data_transfer(req, pricing)
             + engine_aws_storage(req, pricing)
             + engine_model_api(req, pricing))

    totals = {sc: _scenario_total(sc, [i for i in items if i.scenario == sc]) for sc in req.scenarios}
    ref = "EXPECTED" if "EXPECTED" in req.scenarios else req.scenarios[0]

    missing = sorted({f"{i.component_id}: {w}" for i in items if i.treatment == Treatment.PENDING for w in i.warnings})
    warnings = sorted({w for i in items if i.scenario == ref and i.treatment == Treatment.INCLUDED for w in i.warnings})
    if calibration_ignored:
        warnings.append("Historical calibration was supplied but ignored: this request is locked (calibration_allowed=False).")
    assumptions_used = sorted({f"{i.component_id} [{i.evidence}]: {i.basis}" for i in items
                               if i.scenario == ref and i.evidence != Evidence.CONFIRMED
                               and i.treatment == Treatment.INCLUDED})

    return EstimateResult(
        calculator_version=CALCULATOR_VERSION,
        use_case_id=req.use_case_id,
        use_case_name=req.use_case_name,
        generated_at=datetime.now(timezone.utc).isoformat(timespec="seconds"),
        scenarios=list(req.scenarios),
        line_items=items,
        totals=totals,
        compute_decisions=decisions,
        overall_confidence=_overall_confidence(items, req.scenarios),
        missing_inputs=missing,
        assumptions_used=assumptions_used,
        warnings=warnings,
        calibration_used=calibration is not None,
        scope_included=list(req.scope_included),
        scope_excluded=list(req.scope_excluded),
        notes=list(req.notes),
        metadata=dict(req.metadata),
    )


@dataclass
class ScenarioTotal:
    scenario: str
    recurring_monthly_usd: float
    annual_recurring_usd: float
    one_time_usd: float
    first_year_usd: float
    databricks_dbu_monthly: float
    databricks_monthly_usd: float
    aws_monthly_usd: float
    pending_recurring_items: int
    pending_one_time_items: int
    status: str


def _scenario_total(sc: str, items: List[LineItem]) -> ScenarioTotal:
    """Totals only ever add INCLUDED lines. PENDING lines are counted, never summed.

        recurring monthly = sum of included monthly lines
        annual recurring  = 12 x recurring monthly           (Year 2 onward)
        first year        = 12 x recurring monthly + one-time (one-time counted once)
    """
    inc = [i for i in items if i.treatment == Treatment.INCLUDED]
    rec = [i for i in inc if i.recurrence == Recurrence.MONTHLY]
    one = [i for i in inc if i.recurrence == Recurrence.ONE_TIME]
    monthly = sum(i.cost_usd for i in rec)
    one_time = sum(i.cost_usd for i in one)
    dbx = [i for i in rec if i.unit == "DBU"]
    dbx_usd = sum(i.cost_usd for i in dbx)
    pend_rec = sum(1 for i in items if i.treatment == Treatment.PENDING and i.recurrence == Recurrence.MONTHLY)
    pend_one = sum(1 for i in items if i.treatment == Treatment.PENDING and i.recurrence == Recurrence.ONE_TIME)
    return ScenarioTotal(sc, monthly, monthly * 12, one_time, monthly * 12 + one_time,
                         sum(i.quantity for i in dbx), dbx_usd, monthly - dbx_usd, pend_rec, pend_one,
                         "COMPLETE" if pend_rec + pend_one == 0 else "PARTIAL_PENDING_INPUTS")


def _overall_confidence(items: List[LineItem], scenarios: List[str]) -> Dict[str, Any]:
    """Confidence reflects how much of the reference-scenario recurring cost rests on
    planning assumptions. Rate quality does not raise it.

        planning-assumption share >= 50%           -> LOW
        planning + range-derived share >= 50%      -> MEDIUM
        otherwise                                  -> HIGH
    Any pending recurring item caps confidence at MEDIUM.
    """
    ref = "EXPECTED" if "EXPECTED" in scenarios else scenarios[0]
    rec = [i for i in items if i.scenario == ref and i.recurrence == Recurrence.MONTHLY]
    priced = [i for i in rec if i.treatment == Treatment.INCLUDED]
    total = sum(i.cost_usd for i in priced)
    if not total:
        return {"rating": "LOW", "reference_scenario": ref, "reason": "No recurring cost could be priced."}
    planning = sum(i.cost_usd for i in priced if i.evidence == Evidence.PLANNING_ASSUMPTION) / total
    ranged = sum(i.cost_usd for i in priced if i.evidence == Evidence.RANGE_DERIVED) / total
    rating = "LOW" if planning >= 0.5 else ("MEDIUM" if planning + ranged >= 0.5 else "HIGH")
    if rating == "HIGH" and any(i.treatment == Treatment.PENDING for i in rec):
        rating = "MEDIUM"
    return {"rating": rating, "reference_scenario": ref,
            "planning_assumption_share": round(planning, 4), "range_derived_share": round(ranged, 4),
            "reason": f"{planning:.0%} of {ref} recurring cost rests on planning assumptions; "
                      f"{ranged:.0%} on team-supplied ranges."}


# =============================================================================
# PART 8  OUTPUT
# =============================================================================

@dataclass
class EstimateResult:
    calculator_version: str
    use_case_id: str
    use_case_name: str
    generated_at: str
    scenarios: List[str]
    line_items: List[LineItem]
    totals: Dict[str, ScenarioTotal]
    compute_decisions: List[ComputeDecision]
    overall_confidence: Dict[str, Any]
    missing_inputs: List[str]
    assumptions_used: List[str]
    warnings: List[str]
    calibration_used: bool
    scope_included: List[str]
    scope_excluded: List[str]
    notes: List[str]
    metadata: Dict[str, Any]

    def to_dict(self) -> Dict[str, Any]:
        return asdict(self)

    def to_json(self, indent: int = 2) -> str:
        return json.dumps(self.to_dict(), indent=indent, default=str)

    def line_item_rows(self) -> List[Dict[str, Any]]:
        return [{**asdict(i), "warnings": "; ".join(i.warnings)} for i in self.line_items]

    def total_rows(self) -> List[Dict[str, Any]]:
        return [asdict(self.totals[s]) for s in self.scenarios]

    def decision_rows(self) -> List[Dict[str, Any]]:
        return [{**asdict(d), "eligible": ", ".join(d.eligible)} for d in self.compute_decisions]

    def cost_by_component(self, scenario: str, engines: Optional[Tuple[str, ...]] = None,
                          component_ids: Optional[Tuple[str, ...]] = None, recurrence: str = Recurrence.MONTHLY) -> float:
        """Sum of included cost for a filtered slice of one scenario."""
        return sum(i.cost_usd for i in self.line_items
                   if i.scenario == scenario and i.treatment == Treatment.INCLUDED and i.recurrence == recurrence
                   and (engines is None or i.engine in engines)
                   and (component_ids is None or i.component_id in component_ids))


def _money(v: Optional[float]) -> str:
    return "PENDING" if v is None else f"${v:,.2f}"


def format_summary(result: EstimateResult) -> str:
    """Plain-language summary suitable for an email, a deck note, or an agent reply."""
    t = result.totals
    ref = result.overall_confidence["reference_scenario"]
    lines = [f"DCP Smart Estimation Calculator v{result.calculator_version}",
             f"Use case: {result.use_case_id} | {result.use_case_name}", ""]
    lines.append("Recurring monthly planning range:")
    for sc in result.scenarios:
        tag = " (operating sensitivity, not a forecast)" if sc == "STRESS" else ""
        lines.append(f"  {sc:<9}{_money(t[sc].recurring_monthly_usd):>14}/month{tag}")
    if any(t[sc].one_time_usd or t[sc].pending_one_time_items for sc in result.scenarios):
        lines.append("One-time costs (separate from recurring):")
        for sc in result.scenarios:
            lines.append(f"  {sc:<9}{_money(t[sc].one_time_usd):>14}")
    lines += ["", f"First-year total ({ref}): {_money(t[ref].first_year_usd)} = 12 x recurring + one-time",
              f"Annual recurring, Year 2 onward ({ref}): {_money(t[ref].annual_recurring_usd)}",
              f"Overall confidence: {result.overall_confidence['rating']} - {result.overall_confidence['reason']}"]
    if result.missing_inputs:
        lines += ["", "Pending (not counted, not zero):"] + [f"  - {m}" for m in result.missing_inputs]
    if result.assumptions_used:
        lines += ["", f"Assumptions behind the {ref} figure:"] + [f"  - {a}" for a in result.assumptions_used]
    if result.warnings:
        lines += ["", "Notes:"] + [f"  - {w}" for w in result.warnings]
    if result.scope_included:
        lines += ["", "Included scope: " + "; ".join(result.scope_included)]
    if result.scope_excluded:
        lines += ["Excluded scope: " + "; ".join(result.scope_excluded)]
    lines += ["", "Internal planning estimate, not an invoice or committed run rate."]
    return "\n".join(lines)


# =============================================================================
# PART 9  PRESETS
# A preset only builds an EstimateRequest. It contains the team's inputs and nothing else.
# To add a preset: write a builder function and register it in PRESETS.
# =============================================================================

# Backfill intensity locked from the presented SEND estimate (deck slide 7), which used
# historical calibration of comparable batch jobs at the time:
#   Expected: 0.55 DBUs for one 3-hour run   High/Stress: 1.56 DBUs per 5-hour run
SEND_BACKFILL_DBU_PER_HOUR = {"LOW": 0.312, "EXPECTED": 0.55 / 3, "HIGH": 1.56 / 5, "STRESS": 1.56 / 5}
SEND_CONTINUOUS_DBU_PER_HOUR = {"LOW": 0.5, "EXPECTED": 1.0, "HIGH": 1.5, "STRESS": 2.0}


def preset_send_us01(retained_storage_tb: float = 10.0, files_per_day: float = 200,
                     encrypted_files_per_day: float = 40, kms_keys: float = 1,
                     migration_gb: float = 10000, s3_read_requests_per_file: Optional[float] = None,
                     scenarios: Optional[List[str]] = None) -> EstimateRequest:
    """SEND_US01 Reporting and Reconciliation (OZONE -> AWS S3 for Databricks).

    Locked to the compute assumptions SEND accepted on 1 Oct 2026, so it reproduces the
    presented figures on every run. Always exactly two processing components: one
    continuous streaming workload and one event-driven resiliency/backfill batch that runs
    1-5 hours when needed (frequency unconfirmed). Storage, file, and KMS values come from
    SEND's 1 Oct 2026 follow-up.
    """
    return EstimateRequest(
        use_case_id="SEND_US01",
        use_case_name="Reporting and Reconciliation",
        scenarios=scenarios or list(SCENARIOS_ALL),
        calibration_allowed=False,
        processing=[
            ProcessingComponent("SEND_US01-C01", "Continuous streaming data processing", "CONTINUOUS_STREAMING",
                                pattern="CONTINUOUS",
                                dbu_per_hour=dict(SEND_CONTINUOUS_DBU_PER_HOUR),
                                dbu_per_hour_basis="PRESENTED_PLANNING_INTENSITY",
                                dbu_per_hour_evidence=Evidence.PLANNING_ASSUMPTION,
                                evidence="One continuously running workload supporting Bronze, Silver, and Gold."),
            ProcessingComponent("SEND_US01-C02", "Event-driven batch resiliency and backfill", "EVENT_DRIVEN_BATCH",
                                pattern="AS_NEEDED", runtime_hours_low=1, runtime_hours_expected=3,
                                runtime_hours_high=5,
                                dbu_per_hour=dict(SEND_BACKFILL_DBU_PER_HOUR),
                                dbu_per_hour_basis="LOCKED_FROM_PRESENTED_HISTORICAL_CALIBRATION",
                                dbu_per_hour_evidence=Evidence.CONFIRMED,
                                evidence="Runs 1 to 5 hours when backfill is needed; frequency unconfirmed."),
        ],
        sql=SqlReporting("SEND_US01-SQL", "Daily and on-demand reporting", concurrent_users=10,
                         working_days_per_month=22, total_users=50),
        transfer=DataTransfer(daily_gb_low=6, daily_gb_expected=8, daily_gb_high=10, transfer_days_per_month=22,
                              initial_transfer_gb=migration_gb,
                              evidence="6-8 GB/day today, 10 GB/day upper planning value next year."),
        storage=AwsStorage(retained_tb=retained_storage_tb, files_per_day=files_per_day,
                           encrypted_files_per_day=encrypted_files_per_day, kms_keys=kms_keys, days_per_month=30,
                           s3_write_requests_per_file=1, s3_read_requests_per_file=s3_read_requests_per_file,
                           kms_requests_per_encrypted_file=1, request_assumptions_confirmed=False,
                           evidence="SEND supplied 8-10 TB retained, 200 files/day, 40 encrypted files/day, 1 KMS key."),
        scope_included=["Databricks processing and SQL", "AWS DataSync", "S3 storage and requests", "KMS"],
        scope_excluded=["Non-production environments", "AXON/MSK allocation", "Replacement processing service"],
        notes=["1 S3 write request per file and 1 KMS request per encrypted file are assumptions."],
        metadata={"source": "SEND intake and 1 Oct 2026 follow-up",
                  "reference_values": {
                      # Core = processing + SQL + recurring DataSync, from deck slide 7.
                      "core_monthly_usd": {"LOW": 146.76, "EXPECTED": 292.60, "HIGH": 531.78, "STRESS": 808.95},
                      # All-in monthly at 10 TB, from deck slide 10.
                      "high_all_in_monthly_usd": 762.81,
                      "high_first_year_usd": 9278.76}},
    )


def preset_ai_rag_model_api() -> EstimateRequest:
    """MD AI Assistant RAG (Developer Experience). Databricks model inference and
    embeddings only; retrieval, vector search, and application compute run on premises."""
    return EstimateRequest(
        use_case_id="AI_RAG_MODEL_API",
        use_case_name="MD AI Assistant RAG",
        scenarios=["LOW", "EXPECTED", "HIGH"],
        model_days_per_month=30,
        model_endpoints=[
            ModelEndpoint("MD-AI-C01", "gpt-5.4-nano", "Router, rerank, answerability", 330, 500, None, 10000, 50, None, 300),
            ModelEndpoint("MD-AI-C02", "gte-large-en", "Query and incremental chunk embeddings", 300, 50, None, 600, 0, 0, 0),
            ModelEndpoint("MD-AI-C03", "gpt-5-4", "Indexing enrichment", 215, 1000, None, 4000, 100, None, 2000),
            ModelEndpoint("MD-AI-C04", "claude-sonnet-4-6", "Final answer", 132, 5000, None, 40000, 300, None, 1500),
        ],
        one_time_model_jobs=[
            OneTimeModelJob("MD-AI-OT-GPT", "gpt-5-4", "Full-corpus indexing enrichment",
                            70_000_000, 75_000_000, 22_000_000, 24_000_000, api_calls=42_600),
            OneTimeModelJob("MD-AI-OT-EMBED", "gte-large-en", "Full-corpus embeddings",
                            33_000_000, 33_000_000, 0, 0, api_calls=15_000),
        ],
        scope_included=["Databricks model inference", "Embedding generation"],
        scope_excluded=["On-premises indexing orchestration", "Retrieval", "Vector storage and search",
                        "Application compute", "General storage"],
        notes=["990 endpoint calls/day stated; 977 allocated; 13/day unallocated and not assigned.",
               "Expected tokens are midpoints of the supplied ranges until first-run actuals exist."],
        metadata={"owner": "Marco Rocco", "product": "Developer Experience (Mastercard Developer)",
                  "stated_calls_per_day": 990,
                  "final_answer_alternatives": ["claude-sonnet-4-6", "gpt-5-4", "gpt-5.4-nano"]},
    )


def new_workload_template() -> Dict[str, Any]:
    """Blank request for a new workload. Fill in, delete unused sections, then
    EstimateRequest.from_dict(...). Keys starting with '_' are comments and are ignored."""
    return {
        "_how_to_use": "Fill in values. Use null for unknown values (they stay PENDING). Delete sections you do not need.",
        "use_case_id": "NEW_WORKLOAD_01",
        "use_case_name": "Describe the workload",
        "scenarios": ["LOW", "EXPECTED", "HIGH"],
        "region": "US_EAST_1",
        "processing": [{
            "_workload_types": list(WORKLOAD_TYPES),
            "component_id": "NEW-C01", "name": "Daily batch ingestion", "workload_type": "SCHEDULED_BATCH",
            "pattern": "SCHEDULED", "runtime_hours_low": 0.5, "runtime_hours_expected": 1.0,
            "runtime_hours_high": 2.0, "runs_per_month": 30, "evidence": "Who supplied these values"}],
        "sql": {"component_id": "NEW-SQL", "name": "Dashboards", "concurrent_users": 5, "working_days_per_month": 22},
        "transfer": {"daily_gb_low": 1, "daily_gb_expected": 2, "daily_gb_high": 4, "transfer_days_per_month": 22,
                     "initial_transfer_gb": None},
        "storage": {"retained_tb": 1.0, "files_per_day": 50, "encrypted_files_per_day": 0, "kms_keys": 0,
                    "days_per_month": 30, "s3_write_requests_per_file": 1, "s3_read_requests_per_file": None},
        "model_endpoints": [],
        "one_time_model_jobs": [],
        "assumptions": {"_note": "Optional overrides of PlanningAssumptions, e.g. {\"batch_dbu_per_hour\": 2.0}"},
        "scope_included": [], "scope_excluded": [], "notes": [],
    }


PRESETS = {
    "SEND_US01": (preset_send_us01, "Streaming + backfill batch + SQL + DataSync + S3/KMS (locked to presented estimate)"),
    "AI_RAG_MODEL_API": (preset_ai_rag_model_api, "Pay-per-token model inference and embeddings"),
}


def list_presets() -> Dict[str, str]:
    return {k: v[1] for k, v in PRESETS.items()}


def load_preset(name: str, **overrides) -> EstimateRequest:
    if name not in PRESETS:
        raise ValueError(f"Unknown preset {name!r}. Available: {sorted(PRESETS)}")
    return PRESETS[name][0](**overrides)


# =============================================================================
# PART 10  OPTIONAL DATABRICKS HELPERS (require Spark; imported lazily)
# =============================================================================

class DatabricksAccountRateOverlay:
    """Use an exact, currently active row from system.billing.account_prices when exactly
    one distinct price exists; otherwise defer to the base provider (the registry).

    Exact-match rules (same as the registry):
      * provider DATABRICKS and unit DBU only; AWS lookups always go to the base provider
      * region must equal the overlay's region (the account and workspace region);
        any other region defers to the base provider, which fails closed
      * the row must be in effect now (price_start_time <= now < price_end_time)
      * cloud AWS, currency USD, and usage unit DBU when those columns exist
    rate_column is the one price column read. It is not guessed: confirm which column
    holds the account rate (for example $0.3465 for Jobs Serverless) with compare_to_registry().
    """

    def __init__(self, spark, base: Optional[PricingProvider] = None, region: str = "US_EAST_1",
                 rate_column: str = "pricing.default"):
        self.spark, self.base = spark, base or RegistryPricingProvider()
        self.region = region.upper()
        self.rate_column = rate_column
        self._cache: Dict[str, Optional[float]] = {}

    def _lookup(self, sku: str) -> Optional[float]:
        if sku in self._cache:
            return self._cache[sku]
        value = None
        try:
            from pyspark.sql import functions as F
            ap = self.spark.table("system.billing.account_prices")
            q = ap.where(F.upper(F.col("sku_name")) == sku.upper())
            if "price_start_time" in ap.columns:
                q = q.where(F.col("price_start_time") <= F.current_timestamp())
            if "price_end_time" in ap.columns:
                q = q.where(F.col("price_end_time").isNull() | (F.col("price_end_time") > F.current_timestamp()))
            for col_name, expected in (("cloud", "AWS"), ("currency_code", "USD"), ("usage_unit", "DBU")):
                if col_name in ap.columns:
                    q = q.where(F.upper(F.col(col_name)) == expected)
            for col in (self.rate_column,):
                try:
                    vals = [r[0] for r in q.select(F.col(col).cast("double")).where(F.col(col).isNotNull()).distinct().collect()]
                    if len(vals) == 1:
                        value = float(vals[0])
                        break
                except Exception:
                    continue
        except Exception:
            value = None
        self._cache[sku] = value
        return value

    def get_rate(self, provider, sku, unit, region) -> RateQuote:
        if provider.upper() == "DATABRICKS" and unit.upper() == "DBU" and region.upper() == self.region:
            live = self._lookup(sku)
            if live is not None:
                base = self.base.get_rate(provider, sku, unit, region)
                warning = None
                if base.usable and abs(base.rate - live) > 1e-9:
                    warning = (f"Live account rate for {sku} (${live:g}/DBU) differs from the approved "
                               f"rate list (${base.rate:g}/DBU); results will not match presented figures.")
                return RateQuote(live, RateStatus.GOVERNED,
                                 f"system.billing.account_prices (live, {self.rate_column})", warning)
        return self.base.get_rate(provider, sku, unit, region)

    def compare_to_registry(self) -> List[Dict[str, Any]]:
        """One row per Databricks DBU rate in the approved list: approved vs live. Use it to
        confirm rate_column holds the account rate before relying on live rates."""
        base = self.base if isinstance(self.base, RegistryPricingProvider) else RegistryPricingProvider()
        rows = []
        for r in base.rates:
            if r.provider == "DATABRICKS" and r.unit == "DBU" and r.region.upper() == self.region:
                live = self._lookup(r.sku)
                rows.append({"sku": r.sku, "approved_rate": r.rate, "approved_status": r.status,
                             "live_rate": live, "live_column": self.rate_column,
                             "result": ("NO SINGLE LIVE ROW" if live is None else
                                        "MATCH" if r.rate is not None and abs(r.rate - live) < 1e-9 else "DIFFERS")})
        return rows

    def get_model_conversion(self, model, serving_mode):
        return self.base.get_model_conversion(model, serving_mode)


def _percentiles(values) -> Tuple[Optional[float], Optional[float], Optional[float]]:
    a = sorted(float(x) for x in values if x is not None and math.isfinite(float(x)))
    if not a:
        return (None, None, None)

    def q(p):
        z = (len(a) - 1) * p
        i, j = math.floor(z), math.ceil(z)
        return a[i] if i == j else a[i] + (a[j] - a[i]) * (z - i)
    return (q(.25), q(.5), q(.75))


def calibrate_from_system_tables(spark, workspace_id: str, lookback_days: int = 90) -> CalibrationData:
    """Read-only calibration from system.billing.usage and system.query.history.

    Continuous peers: jobs running >= 60 days and >= 18 hours/day (monthly DBU).
    Batch peers:      jobs running <= 10 days and <= 10 hours/day (DBU per hour).
    SQL peers:        SQL Pro warehouses (monthly DBU).
    Results depend on the 90-day window, so they change over time. Lock values in a
    preset (dbu_per_hour) once an estimate has been presented.
    """
    from pyspark.sql import functions as F
    from pyspark.sql.window import Window

    out = CalibrationData(source=f"system.billing.usage workspace {workspace_id}, {lookback_days} days")
    u = (spark.table("system.billing.usage")
         .where(F.col("workspace_id").cast("string") == workspace_id)
         .where(F.col("usage_start_time") >= F.date_sub(F.current_timestamp(), lookback_days))
         .select("usage_start_time", "usage_end_time", F.col("usage_quantity").cast("double").alias("dbu"),
                 F.upper("sku_name").alias("sku"),
                 F.coalesce(F.col("usage_metadata.job_id").cast("string"),
                            F.col("usage_metadata.cluster_id").cast("string")).alias("resource"),
                 F.col("usage_metadata.warehouse_id").cast("string").alias("warehouse")))
    jobs = (u.where(F.col("sku").contains("JOBS") & F.col("resource").isNotNull()).groupBy("resource")
            .agg(F.sum("dbu").alias("dbu"), F.countDistinct(F.to_date("usage_start_time")).alias("days"),
                 F.sum((F.unix_timestamp("usage_end_time") - F.unix_timestamp("usage_start_time")) / 3600).alias("hours"))
            .withColumn("hpd", F.col("hours") / F.greatest("days", F.lit(1))))
    cont = [r[0] for r in jobs.where((F.col("days") >= 60) & (F.col("hpd") >= 18))
            .select(F.col("dbu") * 30 / lookback_days).collect()]
    batch = [r[0] for r in jobs.where((F.col("days") <= 10) & (F.col("hpd") <= 10) & (F.col("hours") > 0))
             .select(F.col("dbu") / F.col("hours")).collect()]
    sql = [r[0] for r in u.where(F.col("sku").contains("SQL") & F.col("sku").contains("PRO") & F.col("warehouse").isNotNull())
           .groupBy("warehouse").agg((F.sum("dbu") * 30 / lookback_days).alias("m")).select("m").collect()]
    out.continuous_peers, out.continuous_monthly_dbu = len(cont), _percentiles(cont)
    out.batch_peers, out.batch_dbu_per_hour = len(batch), _percentiles(batch)
    out.sql_peers, out.sql_monthly_dbu = len(sql), _percentiles(sql)
    try:
        q = (spark.table("system.query.history").where(F.col("workspace_id").cast("string") == workspace_id)
             .where(F.col("start_time") >= F.date_sub(F.current_timestamp(), lookback_days))
             .where(F.col("end_time").isNotNull()))
        ev = (q.select(F.col("start_time").alias("t"), F.lit(1).alias("d"))
              .unionByName(q.select(F.col("end_time").alias("t"), F.lit(-1).alias("d")))
              .groupBy("t").agg(F.sum("d").alias("d")))
        w = Window.orderBy("t").rowsBetween(Window.unboundedPreceding, 0)
        out.peak_concurrent_statements = ev.withColumn("a", F.sum("d").over(w)).agg(F.max("a")).first()[0]
        if "executed_by" in q.columns:
            peak_users = q.groupBy("start_time").agg(F.countDistinct("executed_by").alias("u")).agg(F.max("u")).first()[0]
            out.ten_concurrent_users_validated = (peak_users or 0) >= 10
    except Exception:
        out.source += " | concurrency unavailable"
    return out

'''
DCP_SOURCE_1 = r'''
"""Exact AWS billing-reference lookup; source period dates retained for audit only."""
import json

MAPPINGS = [
 ('DATASYNC','DataSync-Bytes','GB','AWS DataSync','USE1-Transferred-Bytes',None,'Data copied (per GB)','per GB',1),
 ('S3','TimedStorage-ByteHrs','GB_MONTH','Amazon Simple Storage Service','TimedStorage-ByteHrs','Standard','Storage','per GB-month',1),
 ('S3','Requests-Tier1','REQUEST_1000','Amazon Simple Storage Service','Requests-Tier1','Standard','Write requests (PUT, COPY, POST, LIST)','per 1,000 requests',1),
 ('S3','Requests-Tier2','REQUEST_1000','Amazon Simple Storage Service','Requests-Tier2','Standard','Read requests (GET, SELECT, all other)','per 1,000 requests',1),
 ('KMS','KMS-Requests','REQUEST_10000','AWS Key Management Service','us-east-1-KMS-Requests',None,'KMS API requests (encrypt, decrypt, generate data key)','per 1,000 requests',10),
 ('KMS','KMS-Keys','KEY_MONTH','AWS Key Management Service','us-east-1-KMS-Keys',None,'KMS key storage','per key-month',1),
]

def confirmed_datasync_unit(row, mapping):
    """User-confirmed link: this exact DataSync charge is per GB."""
    return (mapping == MAPPINGS[0] and row.get('service_name') == mapping[3]
            and row.get('region') == 'us-east-1' and row.get('usage_type') == mapping[4]
            and row.get('charge_type') == 'Data copied (per GB)'
            and row.get('price_unit') == 'per unit (unit not reported)')

def matching_rows(rows, mapping):
    service,sku,unit,name,usage,storage,charge,price_unit,factor=mapping
    return [r for r in rows if r['service_name']==name and r['region']=='us-east-1'
            and r['usage_type']==usage and r.get('s3_storage_class')==storage and r['charge_type']==charge]

def usable_row(row, mapping, basis):
    rate=row.get('billed_rate' if basis=='BILLED' else 'list_price')
    return ((row.get('price_unit')==mapping[7] or confirmed_datasync_unit(row,mapping))
            and rate is not None and rate>=0
            and (row.get('rate_status') or '').startswith('REFERENCE_ONLY'))

def row_order(row, basis):
    # Same ordering as SQL: independent of input ordering and source periods.
    number=lambda key: row[key] if row.get(key) is not None else -1
    return (row.get('source_row_id') or '', row.get('price_unit') or '',
            number('billed_rate' if basis=='BILLED' else 'list_price'),
            number('list_price'), number('billed_rate'), row.get('rate_status') or '')

def choose_row(rows, mapping, basis):
    if basis not in ('BILLED','LIST'): raise ValueError('basis must be BILLED or LIST')
    usable=[r for r in matching_rows(rows,mapping) if usable_row(r,mapping,basis)]
    return min(usable,key=lambda row:row_order(row,basis)) if usable else None

def select_rate(rows, mapping, as_of=None, basis='BILLED'):
    """Compatibility as_of is ignored. Select one usable row deterministically."""
    row=choose_row(rows,mapping,basis)
    return row['billed_rate' if basis=='BILLED' else 'list_price']*mapping[-1] if row is not None else None

def apply_aws_rates(request, rates):
    """Select exact AWS records without filtering source dates before constructing the pricing provider."""
    if 'aws_rows' not in rates:
        return rates
    meta=request.get('_aws_pricing') or {}
    if not isinstance(meta,dict): raise ValueError('_aws_pricing must be an object')
    as_of=rates['as_of']  # AWS request as_of is ignored; preserve Databricks pricing date.
    basis=str(meta.get('basis','BILLED')).upper()
    if basis not in ('BILLED','LIST'): raise ValueError('AWS basis must be BILLED or LIST')
    result=dict(rates,as_of=as_of,rows=[x for x in rates['rows'] if x['provider']!='AWS'])
    for mapping in MAPPINGS:
        service,sku,unit,name,usage,storage,charge,price_unit,factor=mapping
        candidates=matching_rows(rates['aws_rows'],mapping)
        chosen=choose_row(candidates,mapping,basis)
        value=chosen['billed_rate' if basis=='BILLED' else 'list_price']*factor if chosen is not None else None
        source=[{k:x.get(k) for k in ('source_row_id','period_start','period_end','price_unit','list_price','billed_rate','rate_status')} for x in ([chosen] if chosen is not None else [])]
        result['rows'].append(dict(provider='AWS',service=service,sku=sku,unit=unit,region='US_EAST_1',rate=value,status='REFERENCE_ONLY' if value is not None else 'PENDING',source='aws_pricing_list; basis='+basis+'; row='+(chosen.get('source_row_id') or 'UNIDENTIFIED' if chosen is not None else 'NONE'),effective_start=as_of,effective_end=None,observed_rate=None,notes=json.dumps(dict(basis=basis,period_validation_applied=False,unit_factor=factor,match_count=len(candidates),usable_match_count=sum(usable_row(x,mapping,basis) for x in candidates),selection_rule='first usable row ordered by source_row_id, price_unit, selected_rate, list_price, billed_rate, rate_status',unit_confirmation="User confirmed Data copied (per GB) is priced per GB" if chosen is not None and confirmed_datasync_unit(chosen,mapping) else None,source_rows=source))))
    result['source']=rates.get('source','')+'; aws_pricing_list; basis='+basis+'; as_of='+as_of
    return result

'''
DCP_SOURCE_2 = r'''
"""Thin adapter between the DCP calculator (notebooks/dcp_estimator.py) and Unity Catalog / Genie.

It does no math. It only:
  * builds the EstimateRequest: a preset ({"preset": "SEND_US01", "preset_args": {...}}) or a plain request JSON,
  * applies what-if overrides: preset keyword arguments (e.g. {"migration_gb": 8000}) and/or dotted paths on the
    request (e.g. {"transfer.daily_gb_high": -1}, {"processing[C02].runs_per_month": 4}),
  * builds the calculator's RegistryPricingProvider from dcp_rate_card (Databricks) and dated aws_pricing_list rows,
  * calls estimate() and returns result.to_dict() reshaped into lists for SQL, plus format_summary().
Validation errors (ValueError) come back as status REJECTED with the calculator's own messages.
"""
import json
from dataclasses import MISSING
from aws_pricing import apply_aws_rates

DISCLAIMER = "Internal planning estimate, not an invoice or committed run rate."
# "Core monthly" in the DCP output format: Databricks processing + SQL + recurring DataSync (no S3/KMS, no model API)
CORE_ENGINES = ("DATA_PROCESSING", "SQL_REPORTING", "DATA_TRANSFER")


def _apply_paths(d, paths):
    for path, val in paths.items():
        head, _, field = path.rpartition(".")
        if not head:
            d[field] = val
        elif head.startswith("processing[") and head.endswith("]"):
            cid = head[len("processing["):-1]
            hits = [c for c in d.get("processing") or [] if c.get("component_id") == cid or str(c.get("component_id", "")).endswith("-" + cid)]
            if not hits:
                raise ValueError(f"Override {path}: no processing component {cid!r}.")
            for c in hits:
                c[field] = val
        else:
            if d.get(head) is None:
                d[head] = {}
            if not isinstance(d[head], dict):
                raise ValueError(f"Override {path}: {head} is not an object.")
            d[head][field] = val
    return d


# Baseline quantities are planning assumptions, not observations. Explicit nulls,
# invalid values, model/workload choices and scope are deliberately never filled.
REQUIRED_DEFAULTS = {
    "processing": {"runtime_hours_low": 1, "runtime_hours_expected": 2,
                   "runtime_hours_high": 3, "runs_per_month": 30},
    "sql": {"concurrent_users": 10},
    "transfer": {"daily_gb_low": 5, "daily_gb_expected": 10, "daily_gb_high": 15},
    "storage": {"retained_tb": 2, "files_per_day": 100, "s3_read_requests_per_file": 1},
    "model_endpoints": {"calls_per_day": 100, "input_tokens_low": 500,
                        "input_tokens_expected": 1000, "input_tokens_high": 1500,
                        "output_tokens_low": 100, "output_tokens_expected": 200, "output_tokens_high": 300},
    "one_time_model_jobs": {"input_tokens_low": 500, "input_tokens_high": 1500,
                            "output_tokens_low": 100, "output_tokens_high": 300},
}
IDENTITY_DEFAULTS = {"processing": "Processing", "sql": "SQL",
                     "model_endpoints": "Model", "one_time_model_jobs": "ModelJob"}


def expand_model_planning(m, request):
    """Expand an explicit, versioned reference scenario; never change pricing math.

    Daily API calls are a TOTAL across reference roles, not user requests.
    The model/corpus choices are hypothetical, never measured workload facts.
    """
    d = json.loads(json.dumps(request))
    if not isinstance(d, dict) or "_model_planning" not in d:
        return d, []
    plan = d["_model_planning"]
    if d.get("_first_estimate") is not True or "preset" in d:
        raise ValueError("Model planning requires _first_estimate=true and cannot wrap a preset.")
    if not isinstance(plan, dict) or plan.get("profile") != "RAG_REFERENCE_V1":
        raise ValueError("Unknown model planning profile; use RAG_REFERENCE_V1.")
    if set(plan) - {"profile", "api_calls_per_day", "include_initial_indexing"}:
        raise ValueError("Unsupported model planning fields.")
    calls = plan.get("api_calls_per_day")
    import math
    if isinstance(calls, bool) or not isinstance(calls, (int, float)) or not math.isfinite(calls) or calls < 0:
        raise ValueError("api_calls_per_day must be a finite non-negative number.")
    indexing = plan.get("include_initial_indexing", False)
    if not isinstance(indexing, bool):
        raise ValueError("include_initial_indexing must be true or false.")
    if d.get("model_endpoints") or d.get("one_time_model_jobs"):
        raise ValueError("Do not combine a reference model scenario with supplied model components; use explicit components instead.")
    states = d.get("_areas") or {}
    if not isinstance(states, dict):
        raise ValueError("_areas must be an object.")
    for area in (["model_endpoints", "one_time_model_jobs"] if indexing else ["model_endpoints"]):
        if states.get(area) in ("EXCLUDED", "NOT_APPLICABLE"):
            raise ValueError("Reference planning conflicts with explicit scope for " + area)
    reference = m.preset_ai_rag_model_api().to_dict()
    endpoints = reference["model_endpoints"]
    reference_calls = sum(item["calls_per_day"] for item in endpoints)
    # Normalize the source role allocation to the supplied total model API calls.
    for item in endpoints:
        item["calls_per_day"] = calls * item["calls_per_day"] / reference_calls
    allocation = "reference weights 330:300:215:132 normalized from 977 total API calls; recurring query embeddings/enrichment are separate from initial full-corpus indexing"
    for item in endpoints:
        item.pop("component_id", None)
    d["model_endpoints"] = endpoints
    if indexing:
        d["one_time_model_jobs"] = reference["one_time_model_jobs"]
        for item in d["one_time_model_jobs"]:
            item.pop("component_id", None)
    audit = [{"field": "_model_planning.profile", "value": {
        "profile": plan["profile"], "basis": "hypothetical source-calculator RAG reference, not measured production usage",
        "api_calls_per_day_total": calls,
        "allocation": allocation,
        "models_and_tokens": endpoints,
        "initial_indexing": d.get("one_time_model_jobs", []),
        "indexing_basis": "independent hypothetical full-corpus tokens; never derived from daily calls" if indexing else "not estimated"
    }, "affects_cost": True}]
    return d, audit


def prepare_defaults(m, request):
    """Return a copy and an audit trail. Only omitted fields are defaultable.

    Apply documented quantity baselines to omitted fields only. Scope is never defaulted.
    Generated identifiers avoid every supplied identifier across all engines.
    """
    d, applied = expand_model_planning(m, request)
    if not isinstance(d, dict) or "preset" in d:
        return d, applied
    def put(obj, key, value, path, quantity=True):
        if key not in obj or (not quantity and (obj[key] is None or isinstance(obj[key], str) and not obj[key].strip())):
            obj[key] = value
            applied.append({"field": path + key, "value": value, "affects_cost": quantity})
    if d.get("_first_estimate") is True:
        put(d, "scenarios", list(m.SCENARIOS_ALL), "", False)
        # Unknown scope is retained, never silently changed to not applicable.
        raw = d.get("_areas")
        if raw is None:
            raw = d["_areas"] = {}
        if isinstance(raw, dict):
            for area in AREAS:
                if area not in raw and not _has(d.get(area)):
                    raw[area] = "UNKNOWN"
    put(d, "use_case_id", "ADHOC", "", False)
    put(d, "use_case_name", "New workload", "", False)
    used = set()
    for area, _, many in SECTIONS:
        values = d.get(area)
        for item in (values if isinstance(values, list) else [values]):
            if isinstance(item, dict) and isinstance(item.get("component_id"), str):
                used.add(item["component_id"])
    for area, cls, many in SECTIONS:
        values = d.get(area)
        if values is None:
            continue
        items = values if many and isinstance(values, list) else [values] if not many and isinstance(values, dict) else []
        for index, item in enumerate(items):
            if not isinstance(item, dict):
                continue
            path = f"{area}[{index}]." if many else area + "."
            if area in IDENTITY_DEFAULTS:
                prefix = IDENTITY_DEFAULTS[area]
                number = index + 1
                while f"{prefix.upper()}-{number:02d}" in used:
                    number += 1
                put(item, "component_id", f"{prefix.upper()}-{number:02d}", path, False)
                if isinstance(item.get("component_id"), str):
                    used.add(item["component_id"])
                label = "role" if area == "model_endpoints" else "description" if area == "one_time_model_jobs" else "name"
                put(item, label, f"{prefix} {index + 1}", path, False)
            # Read non-null numeric defaults from the source dataclass first.
            # None denotes an unknown in the core, not a usable planning quantity.
            core_fields = {f.name: f for f in m.fields(getattr(m, cls))}
            for field, definition in core_fields.items():
                value = definition.default
                if isinstance(value, (int, float)) and not isinstance(value, bool):
                    put(item, field, value, path)
            original = dict(item)
            defaults = REQUIRED_DEFAULTS[area]
            for field, value in defaults.items():
                if area == "processing":
                    workload = item.get("workload_type")
                    if workload not in m.WORKLOAD_TYPES or workload == "CONTINUOUS_STREAMING":
                        continue
                    if field == "runs_per_month" and workload == "EVENT_DRIVEN_BATCH":
                        continue  # preserve the core's existing event-driven scenario defaults
                if area == "model_endpoints" and field.endswith("_expected"):
                    base = field.removesuffix("_expected")
                    if original.get(base + "_low") is not None and original.get(base + "_high") is not None:
                        continue  # retain the core's midpoint-of-supplied-token-range behavior
                definition = core_fields[field]
                if definition.default is not MISSING and definition.default is not None:
                    value = definition.default
                # Explicit unknowns and supplied scenario values remain unchanged.
                put(item, field, value, path)
    if d.get("model_endpoints"):
        put(d, "model_days_per_month", m.EstimateRequest.__dataclass_fields__["model_days_per_month"].default, "")
    # Engine planning defaults stay in PlanningAssumptions, so source upgrades and
    # user assumption overrides continue to govern calculation without duplication.
    assumptions = d.get("assumptions") or {}
    if isinstance(assumptions, dict):
        core = m.PlanningAssumptions()
        keys = set()
        scenarios = d.get("scenarios") or ["LOW", "EXPECTED", "HIGH"]
        for item in d.get("processing") or []:
            if not isinstance(item, dict):
                continue
            streaming = item.get("workload_type") == "CONTINUOUS_STREAMING"
            if streaming:
                keys.add("continuous_hours_per_month")
            fixed = item.get("dbu_per_hour")
            if not isinstance(fixed, dict) or any(sc not in fixed for sc in scenarios):
                keys.add("continuous_dbu_per_hour" if streaming else "batch_dbu_per_hour")
            if item.get("workload_type") == "EVENT_DRIVEN_BATCH" and item.get("runs_per_month") is None:
                keys.add("unconfirmed_event_runs_per_month")
        if d.get("sql") is not None:
            keys.update(("sql_active_hours_per_day", "sql_concurrency_factor", "sql_dbu_per_hour_per_band", "sql_users_per_capacity_band"))
        if d.get("model_endpoints") and "STRESS" in scenarios:
            keys.add("model_stress_call_multiplier")
        for key in sorted(keys):
            if key not in assumptions:
                applied.append({"field": "assumptions." + key, "value": getattr(core, key), "affects_cost": True})
    return d, applied


def build_request(m, request, overrides=None):
    overrides = dict(overrides or {})
    paths = {k: v for k, v in overrides.items() if "." in k or "[" in k}
    kwargs = {k: v for k, v in overrides.items() if k not in paths}
    if "preset" in request:
        args = {**(request.get("preset_args") or {}), **kwargs}
        req = m.load_preset(request["preset"], **args)
        if not paths:
            return req
        d = req.to_dict()
    else:
        if kwargs:
            paths.update(kwargs)
        d = json.loads(json.dumps(request))
    return m.EstimateRequest.from_dict(prepare_defaults(m, _apply_paths(d, paths))[0])


def build_pricing(m, rates):
    """rates = {"as_of": "YYYY-MM-DD", "source": ..., "rows": [RateRecord fields...]}. Only these rows are used."""
    fields = {"provider", "service", "sku", "unit", "region", "rate", "status", "source",
              "effective_start", "effective_end", "observed_rate", "notes"}
    records = []
    for r in (rates or {}).get("rows") or []:
        rec = {k: r.get(k) for k in fields if r.get(k) is not None or k in ("rate", "effective_end", "observed_rate")}
        rec.setdefault("notes", "")
        rec.setdefault("effective_start", "2026-01-01")
        records.append(m.RateRecord(**rec))
    as_of = (rates or {}).get("as_of") or m.DEFAULT_AS_OF
    return m.RegistryPricingProvider(rates=records, conversions=m.DEFAULT_MODEL_CONVERSIONS, as_of=as_of)


def _split(s):
    cid, _, rest = s.partition(": ")
    return {"component_id": cid, "reason": rest or s}


def shape(m, result, rates, areas=None):
    d = result.to_dict()
    totals = []
    c2 = lambda x: None if x is None else float(f"{x:.2f}")   # same rounding as the calculator's format_summary
    for sc in d["scenarios"]:
        t = d["totals"][sc]
        core = result.cost_by_component(sc, engines=CORE_ENGINES)   # calculator's own slice: processing + SQL + DataSync
        totals.append({"scenario": sc, "label": "STRESS (operating sensitivity, not a forecast)" if sc == "STRESS" else sc,
                       "recurring_monthly_usd": c2(t["recurring_monthly_usd"]), "core_monthly_usd": c2(core),
                       "annual_usd": c2(t["annual_recurring_usd"]), "one_time_usd": c2(t["one_time_usd"]),
                       "first_year_usd": c2(t["first_year_usd"]), "databricks_dbu": c2(t["databricks_dbu_monthly"]),
                       "databricks_usd": c2(t["databricks_monthly_usd"]), "aws_usd": c2(t["aws_monthly_usd"]),
                       "pending_items": t["pending_recurring_items"] + t["pending_one_time_items"], "status": t["status"]})
    lines = [{**li, "warnings": "; ".join(li["warnings"])} for li in d["line_items"]]
    decisions = [{**x, "eligible": ", ".join(x["eligible"])} for x in d["compute_decisions"]]
    used = sorted({f"{li['rate_status']} ${li['rate']:g}/{li['unit']} - {li['rate_source']}" for li in d["line_items"] if li["rate"] is not None})
    return {"status": "OK", "errors": [],
            "header": {"calculator_version": d["calculator_version"], "use_case_id": d["use_case_id"], "use_case_name": d["use_case_name"],
                       "generated_at": d["generated_at"], "rate_card_source": (rates or {}).get("source"),
                       "rate_card_as_of": (rates or {}).get("as_of"), "calibration_used": d["calibration_used"]},
            "totals": totals, "line_items": lines, "compute_decisions": decisions,
            "confidence": d["overall_confidence"],
            "pending": [_split(s) for s in d["missing_inputs"]],
            "assumptions": d["assumptions_used"], "warnings": d["warnings"],
            "scope": {"included": d["scope_included"], "excluded": d["scope_excluded"], "rates_used": used},
            "areas": areas or [], "notes": d["notes"], "summary": m.format_summary(result), "disclaimer": DISCLAIMER}


def run(m, request, rates, overrides=None, named=None):
    """Entry point used by the Unity Catalog function. Always returns JSON text.
    named = True / False runs the input check first (named use case / ad-hoc or pasted JSON): if anything required is
    missing or invalid, nothing is priced and status NEEDS_INPUT lists each question. named = None skips the check."""
    if named is not None:
        blocking = [r for r in check(m, request, overrides, named) if r["blocking"]]
        if blocking:
            step = ("Preserve the original request and all supplied facts. Merge only the user answers into "
                    "their request sections and explicit scope states into _areas; never infer NOT_APPLICABLE. "
                    "For prose/rows use _first_estimate=true, omit missing defaultable quantities, and retain "
                    "unknown scope. Ask only about unresolved invalid, conflicting or unsupported inputs. "
                    "Run dcp_check_inputs(p_request => updated_json) again; when READY run "
                    "dcp_calc_totals(p_request => updated_json) with identical JSON. Do not use the legacy input builder.")
            return json.dumps({"status": "NEEDS_INPUT", "next_step": step, "totals": [], "line_items": [], "compute_decisions": [], "confidence": None,
                               "errors": [f"{r['issue']} {r['field']}" + (f" ({r['component_id']})" if r["component_id"] else "")
                                          + (f", received {r['received']}" if r["received"] is not None else "") + f": {r['question']}"
                                          for r in blocking],
                               "pending": [], "assumptions": [], "warnings": [], "scope": None, "notes": [],
                               "header": {"calculator_version": getattr(m, "CALCULATOR_VERSION", None)}, "summary": None,
                               "disclaimer": DISCLAIMER})
    try:
        req = json.loads(request) if isinstance(request, str) else request
        rt = json.loads(rates) if isinstance(rates, str) and rates else (rates or {})
        rt = apply_aws_rates(req, rt)
        ov = json.loads(overrides) if isinstance(overrides, str) and overrides else (overrides or {})
        if not isinstance(req, dict):
            raise ValueError(f"Request must be a JSON object, got {type(req).__name__}.")
        if not isinstance(ov, dict):
            raise ValueError("Overrides must be a JSON object of field: value pairs.")
        built = build_request(m, req, ov)
        result = m.estimate(built, build_pricing(m, rt))
        _, defaults = prepare_defaults(m, _apply_paths(json.loads(json.dumps(req)), ov)) if "preset" not in req else (req, [])
        if defaults:
            result.assumptions_used.extend("Default applied: " + row["field"] + " = " + json.dumps(row["value"]) for row in defaults)
        cost_defaults = [row for row in defaults if row["affects_cost"]]
        if cost_defaults:
            result.overall_confidence = {**result.overall_confidence, "rating": "LOW",
                "reason": "LOW confidence: omitted inputs used calculator or supplemental planning defaults: " +
                          "; ".join(row["field"] + " = " + json.dumps(row["value"]) for row in cost_defaults) +
                          ". Replace these defaults with measured workload values for a more reliable estimate."}
        prepared, _ = prepare_defaults(m, _apply_paths(json.loads(json.dumps(req)), ov))
        output = shape(m, result, rt, area_states(built, prepared.get("_areas"), named))
        if req.get("_first_estimate") is True:
            unknown = [row["area"] for row in output["areas"] if row["state"] in ("UNKNOWN", "UNCONFIRMED")]
            pending = [{"component_id": area, "reason": "Scope unresolved; not estimated or counted as zero."} for area in unknown]
            metadata = req.get("metadata") or {}
            deferred = metadata.get("deferred_inputs", []) if isinstance(metadata, dict) else []
            if isinstance(deferred, list):
                for index, item in enumerate(deferred):
                    if isinstance(item, dict):
                        pending.append({"component_id": str(item.get("component_id") or item.get("area") or f"deferred-{index+1}"),
                                        "reason": "Deferred; not estimated: " + str(item.get("reason") or "needs clarification")})
            output["notes"].insert(0, "FIRST ESTIMATE: provisional estimate for priced areas; see pending scope and assumptions.")
            if pending:
                reason = "First estimate is incomplete. Not estimated: " + "; ".join(row["component_id"] + ": " + row["reason"] for row in pending)
                output["warnings"].append(reason)
                output["pending"].extend(pending)
                for total in output["totals"]:
                    total["pending_items"] += len(pending)
                    total["status"] = "PARTIAL_PENDING_INPUTS"
                output["confidence"] = {**output["confidence"], "rating": "LOW",
                                        "reason": reason + " " + output["confidence"]["reason"]}
            output["summary"] = "FIRST ESTIMATE — provisional priced-area subtotal.\n" + output["summary"]
            if pending:
                output["summary"] += "\n" + reason
        fallback_lines = [li for li in output['line_items'] if 'fallback price used' in str(li.get('warnings', ''))]
        if fallback_lines:
            message = 'PROVISIONAL estimate, not a governed estimate: fallback prices used. ' + '; '.join(sorted({li['warnings'] for li in fallback_lines}))
            output['notes'].insert(0, message)
            output['warnings'].append(message)
            output['confidence'] = {**output['confidence'], 'rating': 'LOW', 'reason': message}
            output['summary'] = message + '\n' + output['summary']
        return json.dumps(output, default=str)
    except (ValueError, TypeError) as e:
        msgs = [x.strip(" -") for x in str(e).replace("Invalid estimate request:", "").split("\n") if x.strip(" -")]
        return json.dumps({"status": "REJECTED", "errors": msgs, "totals": [], "line_items": [], "compute_decisions": [],
                           "confidence": None, "pending": [], "assumptions": [], "warnings": [], "scope": None, "notes": [],
                           "header": {"calculator_version": getattr(m, "CALCULATOR_VERSION", None)}, "summary": None,
                           "disclaimer": DISCLAIMER})


# ---- input check: run BEFORE estimating, so missing or mistyped inputs are asked for instead of priced as PENDING ----
# REQUIRED = no calculator default exists, so the cost would come back PENDING (or the request would be rejected).
# Omitted required quantities receive the explicit planning baselines above before checks.
# Supplied values (including null) and scope are preserved. No pricing math is performed here.

SECTIONS = (("processing", "ProcessingComponent", True), ("sql", "SqlReporting", False),
            ("transfer", "DataTransfer", False), ("storage", "AwsStorage", False),
            ("model_endpoints", "ModelEndpoint", True), ("one_time_model_jobs", "OneTimeModelJob", True))
STREAMING_MODES = ("TRUE_CONTINUOUS_LOW_LATENCY", "INCREMENTAL_AVAILABLE_NOW", "UNCONFIRMED")
LATENCIES = ("SECONDS", "MINUTES_OR_MORE", "UNCONFIRMED")
QUESTIONS = {
    "use_case_id": "What ID should this use case have (for example NEW_WORKLOAD_01)?",
    "use_case_name": "What is the business name of this use case?",
    "workload_type": "Which workload type is it: CONTINUOUS_STREAMING, EVENT_DRIVEN_BATCH, SCHEDULED_BATCH, ML_TRAINING or BATCH_SCORING?",
    "runtime_hours_expected": "How many hours does each run take (optionally a low and high)?",
    "runtime_hours_low": "What is the shortest runtime per run, in hours?",
    "runtime_hours_high": "What is the longest runtime per run, in hours?",
    "runs_per_month": "How many runs per month?",
    "concurrent_users": "How many concurrent SQL users are there?",
    "daily_gb_expected": "How many GB move through DataSync per day (0 if there is only a one-time migration)?",
    "daily_gb_low": "What is the lowest daily DataSync volume, in GB?",
    "daily_gb_high": "What is the highest daily DataSync volume, in GB?",
    "retained_tb": "How many TB are retained in S3?",
    "files_per_day": "How many files are written to S3 per day?",
    "s3_read_requests_per_file": "How many times is each file read?",
    "s3_write_requests_per_file": "How many S3 write requests are made per file?",
    "kms_requests_per_encrypted_file": "How many KMS requests are made per encrypted file?",
    "model": "Which model is called?",
    "calls_per_day": "How many model calls are made per day?",
    "input_tokens_expected": "How many input tokens per call (or a low and high)?",
    "output_tokens_expected": "How many output tokens per call (or a low and high)?",
    "input_tokens_low": "What is the low input token count?",
    "input_tokens_high": "What is the high input token count?",
    "output_tokens_low": "What is the low output token count?",
    "output_tokens_high": "What is the high output token count?",
}
# Guided intake: every field a technician can be asked about, per area (internal fields such as evidence are left out).
# REQUIRED = no default (the cost would be PENDING); DEFAULT = the calculator applies a planning default - show it.
INTAKE_REQUIRED = {"processing": ("workload_type", "runtime_hours_expected", "runs_per_month"), "sql": ("concurrent_users",),
                   "transfer": ("daily_gb_expected",), "storage": ("retained_tb", "files_per_day", "s3_read_requests_per_file"),
                   "model_endpoints": ("model", "calls_per_day", "input_tokens_expected", "output_tokens_expected"),
                   "one_time_model_jobs": ("model", "input_tokens_low", "input_tokens_high", "output_tokens_low", "output_tokens_high")}
INTAKE_SKIP = {"component_id", "name", "evidence", "dbu_per_hour_basis", "dbu_per_hour_evidence", "role", "description"}
QUESTIONS.update({
    "quantity": "How many identical copies of this workload run?", "pattern": "What is the run pattern: CONTINUOUS, SCHEDULED or AS_NEEDED?",
    "dbu_per_hour": "Is the DBU per hour known (for example from a test run)?", "requires_gpu": "Does it need GPUs?",
    "requires_custom_runtime": "Does it need a custom runtime?", "requires_custom_networking": "Does it need custom networking?",
    "declarative_pipeline_preferred": "Should it run as a declarative (Lakeflow) pipeline?",
    "streaming_mode": "Is the streaming truly continuous low-latency, or incremental (available-now)?",
    "latency_requirement": "What latency is needed: seconds, or minutes or more?",
    "working_days_per_month": "How many working days per month are the reports used?", "total_users": "How many users in total?",
    "transfer_days_per_month": "On how many days per month does data move?",
    "initial_transfer_gb": "Is there a one-time migration, and how many GB?",
    "encrypted_files_per_day": "How many files per day are encrypted with KMS?", "kms_keys": "How many customer-managed KMS keys?",
    "days_per_month": "On how many days per month are files written?",
    "request_assumptions_confirmed": "Are the S3 / KMS requests-per-file values confirmed?",
    "serving_mode": "Is the model billed pay-per-token?", "api_calls": "How many API calls does the one-time job make?"})
SCENARIO_BOUND = {"LOW": "low", "EXPECTED": "expected", "HIGH": "high", "STRESS": "high"}
# Every calculator area must be INCLUDED (it has inputs), EXCLUDED, UNKNOWN or NOT_APPLICABLE before an estimate is final.
# The state of an area without inputs is given in the request as "_areas" (keys starting with _ are ignored by the calculator).
AREAS = {"processing": "Databricks processing (streaming or batch jobs)", "sql": "SQL reporting / dashboards",
         "transfer": "AWS DataSync transfer or migration", "storage": "S3 storage, requests and KMS",
         "model_endpoints": "model API endpoints (pay per token)", "one_time_model_jobs": "one-time model jobs (e.g. initial indexing)"}
AREA_STATES = ("INCLUDED", "EXCLUDED", "UNKNOWN", "NOT_APPLICABLE")
AREA_NEEDS = {"processing": "the workload type, runtime per run and runs per month", "sql": "the number of concurrent SQL users",
              "transfer": "the GB per day moved through DataSync", "storage": "the TB retained, files written per day and reads per file",
              "model_endpoints": "the model, calls per day and input / output tokens per call",
              "one_time_model_jobs": "the model and the total input / output token range"}


def _has(section):
    return bool(section) if isinstance(section, list) else section is not None


def area_states(req, raw=None, named=None):
    """State of each calculator area for the result: INCLUDED when it has inputs, else the state given in _areas.
    A named use case keeps the scope it was presented with, so its areas without inputs are NOT_APPLICABLE."""
    raw = {str(k).lower(): str(v).upper() for k, v in raw.items()} if isinstance(raw, dict) else {}
    out = []
    for a in AREAS:
        state = "INCLUDED" if _has(getattr(req, a, None)) else raw.get(a) or ("NOT_APPLICABLE" if named else "UNCONFIRMED")
        out.append({"area": a, "state": state})
    return out


class _Issues:
    def __init__(self):
        self.rows = []

    def add(self, section, cid, field, issue, expected, received=None, blocking=True, question=None):
        self.rows.append({"section": section, "component_id": cid, "field": field, "issue": issue, "blocking": blocking,
                          "expected": expected, "received": None if received is None else json.dumps(received, default=str),
                          "question": question or QUESTIONS.get(field) or f"Please provide {field} for {cid or section}."})

    def has(self, section, cid, field):
        return any(r["section"] == section and r["component_id"] == cid and r["field"] == field for r in self.rows)


def _is_num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def _check_types(m, typ, d, section, cid, out):
    """Every supplied value must have the declared type: numbers as numbers (30, not "30"), true/false, text."""
    import difflib, math
    allowed = {f.name: f for f in m.fields(typ)}
    for k, v in d.items():
        if k.startswith("_"):
            continue
        if k not in allowed:
            near = difflib.get_close_matches(k, list(allowed), 1)
            out.add(section, cid, k, "UNKNOWN_FIELD", f"one of {sorted(allowed)}", k,
                    question=f"{k!r} is not a {section} field" + (f" - did you mean {near[0]!r}?" if near else "; please remove or rename it."))
            continue
        if v is None:
            continue
        f_, t = allowed[k], m._type_text(allowed[k])
        if m._is_numeric_field(f_):
            whole = t in ("int", "Optional[int]")
            if not _is_num(v):
                out.add(section, cid, k, "WRONG_TYPE", "a whole number" if whole else "a number", v,
                        question=f"{k} must be a number without quotes (got {v!r}). What is the correct value?")
            elif not math.isfinite(v) or v < 0:
                out.add(section, cid, k, "INVALID_VALUE", "a number of 0 or more", v,
                        question=f"{k} cannot be {v!r}. What is the correct value (0 or more)?")
            elif whole and v != int(v):
                out.add(section, cid, k, "WRONG_TYPE", "a whole number", v,
                        question=f"{k} must be a whole number (got {v!r}). What is the correct value?")
        elif m._is_bool_field(f_) and not isinstance(v, bool):
            out.add(section, cid, k, "WRONG_TYPE", "true or false", v, question=f"Is {k} true or false (got {v!r})?")
        elif m._is_str_field(f_) and not isinstance(v, str):
            out.add(section, cid, k, "WRONG_TYPE", "text", v, question=f"{k} must be text (got {v!r}). What is the correct value?")
        elif t.startswith("Optional[Dict") and not (isinstance(v, dict) and all(_is_num(x) for x in v.values())):
            out.add(section, cid, k, "WRONG_TYPE", 'a scenario map such as {"EXPECTED": 1.0, "HIGH": 1.5}', v)
    for k in m._required_fields(typ):
        if d.get(k) is None:
            out.add(section, cid, k, "MISSING", "required", None)


def _check_enum(d, field, values, section, cid, out):
    v = d.get(field)
    if isinstance(v, str) and v not in values:
        out.add(section, cid, field, "INVALID_VALUE", f"one of {list(values)}", v,
                question=f"{field} {v!r} is not recognised. Which one applies: {', '.join(values)}?")


def _need(d, field, section, cid, out):
    if d.get(field) is None and not out.has(section, cid, field):
        out.add(section, cid, field, "MISSING", "required: no default, the cost would be PENDING", None)


def _check_range(d, base, scenarios, section, cid, out, has_expected=True):
    """A low / expected / high value per scenario. The expected value (or, without an expected field, low and high)
    is required; a missing low or high bound only leaves that scenario PENDING, so it is reported but not blocking."""
    lo, ex, hi = (d.get(f"{base}_{b}") for b in ("low", "expected", "high"))
    if has_expected:
        if ex is None and lo is None and hi is None:
            _need(d, f"{base}_expected", section, cid, out)
            return
        if ex is None and "EXPECTED" in scenarios and not (base.endswith("tokens") and lo is not None and hi is not None):
            _need(d, f"{base}_expected", section, cid, out)
    else:
        for b in ("low", "high"):
            _need(d, f"{base}_{b}", section, cid, out)
        return
    for sc in scenarios:
        b = SCENARIO_BOUND.get(sc)
        if b in ("low", "high") and d.get(f"{base}_{b}") is None and not out.has(section, cid, f"{base}_{b}"):
            out.add(section, cid, f"{base}_{b}", "RANGE_BOUND_MISSING", f"optional: without it {sc} is PENDING", None, blocking=False)


def _check_request(m, d, out):
    if not isinstance(d, dict):
        out.add("request", None, "request", "WRONG_TYPE", "a JSON object", d, question="Please send the request as a JSON object.")
        return
    if "_first_estimate" in d and not isinstance(d["_first_estimate"], bool):
        out.add("request", None, "_first_estimate", "WRONG_TYPE", "true or false", d["_first_estimate"])
    top = {k: v for k, v in d.items() if k not in {s for s, _, _ in SECTIONS} and k != "assumptions"}
    _check_types(m, m.EstimateRequest, top, "request", None, out)
    scenarios = d.get("scenarios") or ["LOW", "EXPECTED", "HIGH"]
    if not isinstance(scenarios, list) or [s for s in scenarios if s not in m.SCENARIOS_ALL]:
        out.add("request", None, "scenarios", "INVALID_VALUE", f"a list drawn from {list(m.SCENARIOS_ALL)}", scenarios)
        scenarios = ["LOW", "EXPECTED", "HIGH"]
    present = 0
    convs = {(c.model, c.serving_mode) for c in m.DEFAULT_MODEL_CONVERSIONS}
    for key, cls, is_list in SECTIONS:
        val = d.get(key)
        if val is None:
            continue
        if is_list and not isinstance(val, list) or not is_list and not isinstance(val, dict):
            out.add(key, None, key, "WRONG_TYPE", "a list of objects" if is_list else "a JSON object", val,
                    question=f"{key} must be {'a list of objects' if is_list else 'a JSON object'}. Please resend it.")
            continue
        for n, item in enumerate(val if is_list else [val]):
            label = f"{key}[{n}]" if is_list else key
            if not isinstance(item, dict):
                out.add(key, None, label, "WRONG_TYPE", "a JSON object", item, question=f"{label} must be a JSON object.")
                continue
            present += 1
            cid = item.get("component_id") if isinstance(item.get("component_id"), str) else label
            _check_types(m, getattr(m, cls), item, key, cid, out)
            if key == "processing":
                _check_enum(item, "workload_type", m.WORKLOAD_TYPES, key, cid, out)
                _check_enum(item, "streaming_mode", STREAMING_MODES, key, cid, out)
                _check_enum(item, "latency_requirement", LATENCIES, key, cid, out)
                _check_enum(item, "dbu_per_hour_evidence", m.Evidence.ALL, key, cid, out)
                if _is_num(item.get("quantity")) and item["quantity"] < 1:
                    out.add(key, cid, "quantity", "INVALID_VALUE", "1 or more", item["quantity"],
                            question="How many identical copies of this workload run (1 or more)?")
                if item.get("workload_type") in m.WORKLOAD_TYPES and item["workload_type"] != "CONTINUOUS_STREAMING":
                    _check_range(item, "runtime_hours", scenarios, key, cid, out)
                    if item["workload_type"] != "EVENT_DRIVEN_BATCH":   # event-driven has a planning default
                        _need(item, "runs_per_month", key, cid, out)
            elif key == "sql":
                if _is_num(item.get("concurrent_users")) and item["concurrent_users"] < 1:
                    out.add(key, cid, "concurrent_users", "INVALID_VALUE", "1 or more", item["concurrent_users"])
            elif key == "transfer":
                _check_range(item, "daily_gb", scenarios, key, cid, out)
            elif key == "storage":
                for f_ in ("retained_tb", "files_per_day", "s3_read_requests_per_file"):
                    _need(item, f_, key, cid, out)
                if "s3_write_requests_per_file" in item:
                    _need(item, "s3_write_requests_per_file", key, cid, out)
                if (item.get("encrypted_files_per_day") or 0) and "kms_requests_per_encrypted_file" in item:
                    _need(item, "kms_requests_per_encrypted_file", key, cid, out)
            else:   # model_endpoints, one_time_model_jobs
                mode = item.get("serving_mode") or "PAY_PER_TOKEN"
                known = sorted(mm for mm, sm in convs if sm == mode)
                if mode != "PAY_PER_TOKEN":
                    out.add(key, cid, "serving_mode", "INVALID_VALUE", "PAY_PER_TOKEN", mode,
                            question="Only pay-per-token model serving can be estimated here. Is it PAY_PER_TOKEN?")
                elif isinstance(item.get("model"), str) and item["model"] not in known:
                    out.add(key, cid, "model", "INVALID_VALUE", f"one of {known}", item["model"],
                            question=f"Model {item['model']!r} has no pricing. Which of these is it: {', '.join(known)}?")
                for base in ("input_tokens", "output_tokens"):
                    _check_range(item, base, scenarios, key, cid, out, has_expected=(key == "model_endpoints"))
    raw = d.get("_areas")
    if raw is not None and not isinstance(raw, dict):
        out.add("request", None, "_areas", "WRONG_TYPE", 'an object such as {"transfer": "NOT_APPLICABLE"}', raw)
        raw = {}
    raw = raw or {}
    for k in raw:
        if k not in AREAS:
            out.add("request", None, f"_areas.{k}", "UNKNOWN_FIELD", f"one of {list(AREAS)}", k,
                    question=f"{k!r} is not a calculator area. The areas are: {', '.join(AREAS)}.")
    unconfirmed = []
    for a, label in AREAS.items():
        state = raw.get(a)
        if isinstance(state, str):
            state = state.upper()
        if state is not None and state not in AREA_STATES:
            out.add("request", None, f"_areas.{a}", "INVALID_VALUE", f"one of {list(AREA_STATES)}", raw.get(a),
                    question=f"Is {label} Included, Excluded, Unknown or Not Applicable?")
        elif _has(d.get(a)):
            if state in ("EXCLUDED", "NOT_APPLICABLE"):
                out.add(a, None, f"_areas.{a}", "INVALID_VALUE", "INCLUDED (inputs were supplied)", raw.get(a),
                        question=f"{label} has inputs but is marked {state}. Should it be included, or should its inputs be removed?")
        elif state == "INCLUDED":
            out.add(a, None, a, "MISSING", "required: the area is included but has no inputs", None,
                    question=f"{label} is included: what are {AREA_NEEDS[a]}?")
        elif state is None:
            unconfirmed.append(a)
    if unconfirmed and present:
        out.add("request", None, "_areas", "AREA_UNCONFIRMED", f"each of {unconfirmed} marked {'/'.join(AREA_STATES)}", ",".join(unconfirmed),
                question="Before the estimate is final, every calculator area must be confirmed. For each of these, is it Included "
                         "(then give its inputs), Excluded, Unknown or Not Applicable: "
                         + "; ".join(AREAS[a] for a in unconfirmed) + "?")
    if not present and "INCLUDED" not in {str(v).upper() for v in raw.values()}:
        out.add("request", None, "workload", "NO_WORKLOAD", "at least one section", None,
                question="What should be estimated? Describe the processing workload (type, runtime per run, runs per month), "
                         "SQL users, daily DataSync GB, S3 storage (TB, files per day, reads per file) or model calls and tokens.")


def check(m, request, overrides=None, named=False):
    """List what must be supplied or corrected before estimating. Named use cases were validated when they were loaded,
    so only the request as built (with any what-if overrides) is validated; ad-hoc and pasted JSON requests are also
    checked for every input that has no calculator default. Anything the calculator itself would reject is reported too."""
    out = _Issues()
    try:
        req = json.loads(request) if isinstance(request, str) else request
    except json.JSONDecodeError as e:
        out.add("request", None, "request", "NOT_JSON", "valid JSON", None,
                question=f"The request is not valid JSON ({e.msg} at line {e.lineno}, column {e.colno}). Please correct and resend it.")
        return out.rows
    try:
        ov = json.loads(overrides) if isinstance(overrides, str) and overrides else (overrides or {})
    except json.JSONDecodeError as e:
        out.add("overrides", None, "overrides", "NOT_JSON", "valid JSON", None,
                question=f"The what-if changes are not valid JSON ({e.msg}). Please resend them as field: value pairs.")
        return out.rows
    if not named and isinstance(req, dict) and "preset" not in req:
        try:
            _check_request(m, prepare_defaults(m, _apply_paths(json.loads(json.dumps(req)), ov))[0] if isinstance(ov, dict) else req, out)
        except (ValueError, TypeError) as e:
            out.add("request", None, "_model_planning", "INVALID_VALUE", "valid planning scenario", None, question=str(e))
    if not any(r["blocking"] for r in out.rows):
        try:   # the calculator's own validation, so the check is never looser than the estimate
            if not isinstance(req, dict):
                raise ValueError(f"Request must be a JSON object, got {type(req).__name__}.")
            if not isinstance(ov, dict):
                raise ValueError("Overrides must be a JSON object of field: value pairs.")
            m.validate_request(build_request(m, req, ov))
        except (ValueError, TypeError) as e:
            for msg in [x.strip(" -") for x in str(e).replace("Invalid estimate request:", "").split("\n") if x.strip(" -")]:
                out.add("request", None, "request", "INVALID_VALUE", "a valid request", None, question=f"{msg}. Please correct it.")
    return out.rows


def run_check(m, request, overrides=None, named=False):
    """Entry point used by the Unity Catalog function dcp_check. Always returns JSON text."""
    rows = check(m, request, overrides, named)
    return json.dumps({"status": "NEEDS_INPUT" if any(r["blocking"] for r in rows) else "READY", "issues": rows}, default=str)


def intake_questions(m):
    """Rows (area, field, type, requirement, default_value, question) for the guided intake, from the request schema."""
    from dataclasses import MISSING
    classes = dict((key, cls) for key, cls, _ in SECTIONS)
    rows = []
    for area, cls in classes.items():
        for f_ in m.fields(getattr(m, cls)):
            if f_.name in INTAKE_SKIP:
                continue
            default = None if f_.default is MISSING else f_.default
            req = "REQUIRED" if f_.name in INTAKE_REQUIRED[area] else ("DEFAULT" if default is not None else "OPTIONAL")
            if area == "processing" and f_.name == "runs_per_month":
                req = "DEFAULT for scheduled/scoring/training batch; EVENT_DRIVEN_BATCH uses scenario planning runs; not used for CONTINUOUS_STREAMING"
            elif area == "processing" and f_.name == "runtime_hours_expected":
                req = "DEFAULT for batch types; not used for CONTINUOUS_STREAMING"
            baseline = REQUIRED_DEFAULTS.get(area, {})
            if f_.name in baseline:
                if default is None:
                    default = baseline[f_.name]
                if not req.startswith("DEFAULT"):
                    req = "DEFAULT (omitted only; explicit null remains unknown)"
            rows.append((area, f_.name, m._type_text(f_), req, None if default is None else json.dumps(default),
                         QUESTIONS.get(f_.name) or f"{f_.name.replace('_', ' ').capitalize()}?"))
    return rows

'''
if "dcp_adapter_" + KEY not in sys.modules:
    for name, code in (('dcp_estimator', DCP_SOURCE_0), ('aws_pricing', DCP_SOURCE_1), ('dcp_adapter', DCP_SOURCE_2)):
        mod = types.ModuleType(name)
        sys.modules[name] = mod
        exec(compile(textwrap.dedent(code), name + '.py', 'exec'), mod.__dict__)
        sys.modules[name + '_' + KEY] = mod
return sys.modules["dcp_adapter_" + KEY].run_check(sys.modules["dcp_estimator_" + KEY], request, overrides, named)
$$
-- @@
CREATE OR REPLACE FUNCTION __FQ__.dcp_request(
  p_workload_type STRING DEFAULT NULL, p_quantity INT DEFAULT NULL,
  p_runtime_hours_low DOUBLE DEFAULT NULL, p_runtime_hours_expected DOUBLE DEFAULT NULL, p_runtime_hours_high DOUBLE DEFAULT NULL,
  p_runs_per_month DOUBLE DEFAULT NULL, p_dbu_per_hour DOUBLE DEFAULT NULL,
  p_latency_requirement STRING DEFAULT NULL, p_streaming_mode STRING DEFAULT NULL,
  p_requires_gpu BOOLEAN DEFAULT NULL, p_requires_custom_runtime BOOLEAN DEFAULT NULL, p_requires_custom_networking BOOLEAN DEFAULT NULL,
  p_concurrent_users INT DEFAULT NULL, p_total_users INT DEFAULT NULL, p_working_days_per_month INT DEFAULT NULL,
  p_daily_gb_low DOUBLE DEFAULT NULL, p_daily_gb_expected DOUBLE DEFAULT NULL, p_daily_gb_high DOUBLE DEFAULT NULL,
  p_transfer_days_per_month INT DEFAULT NULL, p_initial_transfer_gb DOUBLE DEFAULT NULL,
  p_retained_tb DOUBLE DEFAULT NULL, p_files_per_day DOUBLE DEFAULT NULL, p_encrypted_files_per_day DOUBLE DEFAULT NULL,
  p_kms_keys DOUBLE DEFAULT NULL, p_s3_read_requests_per_file DOUBLE DEFAULT NULL,
  p_model STRING DEFAULT NULL, p_calls_per_day DOUBLE DEFAULT NULL,
  p_input_tokens_low DOUBLE DEFAULT NULL, p_input_tokens_expected DOUBLE DEFAULT NULL, p_input_tokens_high DOUBLE DEFAULT NULL,
  p_output_tokens_low DOUBLE DEFAULT NULL, p_output_tokens_expected DOUBLE DEFAULT NULL, p_output_tokens_high DOUBLE DEFAULT NULL,
  p_region STRING DEFAULT 'US_EAST_1', p_use_case_id STRING DEFAULT 'ADHOC', p_use_case_name STRING DEFAULT 'Ad-hoc estimate',
  p_scenarios STRING DEFAULT NULL, p_component_id STRING DEFAULT NULL, p_pattern STRING DEFAULT NULL,
  p_storage_days_per_month INT DEFAULT NULL, p_s3_write_requests_per_file DOUBLE DEFAULT NULL,
  p_kms_requests_per_encrypted_file DOUBLE DEFAULT NULL, p_serving_mode STRING DEFAULT 'PAY_PER_TOKEN', p_model_days_per_month INT DEFAULT 30,
  p_included_areas STRING DEFAULT NULL, p_excluded_areas STRING DEFAULT NULL, p_unknown_areas STRING DEFAULT NULL,
  p_not_applicable_areas STRING DEFAULT NULL,
  p_one_time_model STRING DEFAULT NULL, p_one_time_component_id STRING DEFAULT NULL, p_one_time_description STRING DEFAULT NULL,
  p_one_time_input_tokens_low DOUBLE DEFAULT NULL, p_one_time_input_tokens_high DOUBLE DEFAULT NULL,
  p_one_time_output_tokens_low DOUBLE DEFAULT NULL, p_one_time_output_tokens_high DOUBLE DEFAULT NULL,
  p_one_time_api_calls DOUBLE DEFAULT NULL, p_one_time_serving_mode STRING DEFAULT NULL,
  p_sql_component_id STRING DEFAULT NULL, p_model_component_id STRING DEFAULT NULL,
  p_request_assumptions_confirmed BOOLEAN DEFAULT NULL)
RETURNS STRING
COMMENT 'Legacy compatibility builder. Do not use for spreadsheet/prose first estimates: prepare canonical JSON with _first_estimate=true instead, preserving omitted quantities for audited defaults and generated identities. This legacy builder materializes defaults and does not track their provenance. Use only these named arguments; never invent aliases. Processing: p_workload_type, p_runtime_hours_low/expected/high, p_runs_per_month, p_component_id. SQL: p_concurrent_users, p_total_users, p_working_days_per_month, p_sql_component_id. Transfer: p_daily_gb_low/expected/high, p_transfer_days_per_month, p_initial_transfer_gb. Storage: p_retained_tb, p_files_per_day, p_s3_read_requests_per_file, optional S3/KMS fields. Recurring model: p_model, p_calls_per_day, p_input_tokens_low/expected/high, p_output_tokens_low/expected/high, p_model_component_id. One-time job: p_one_time_model, p_one_time_input_tokens_low/high, p_one_time_output_tokens_low/high, p_one_time_api_calls, p_one_time_component_id. Missing required inputs are returned by dcp_calc_* validation; never fill them. Defaults: US_EAST_1, 22 SQL/transfer days, 30 storage/model days, 1 S3 write request/file, 1 KMS request/encrypted file. Daily frequency is not a runs/month value; only EVENT_DRIVEN_BATCH has a planning default. One runtime per run applies to all scenarios. For the standard four-scenario estimate explicitly request LOW,EXPECTED,HIGH,STRESS; label STRESS operating sensitivity, not a forecast. Confirm each area using INCLUDED, EXCLUDED, UNKNOWN, NOT_APPLICABLE parameters.'
RETURN to_json(named_struct(
  'use_case_id', p_use_case_id, 'use_case_name', p_use_case_name,
  'scenarios', transform(split(coalesce(CASE WHEN upper(trim(p_scenarios)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_scenarios END, 'LOW,EXPECTED,HIGH'), ','), x -> upper(trim(x))),
  'model_days_per_month', coalesce(p_model_days_per_month, 30),
  '_areas', map_from_entries(concat(transform(filter(split(lower(coalesce(CASE WHEN upper(trim(p_included_areas)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_included_areas END, '')), '[ ,;]+'), x -> x <> ''), x -> struct(x AS key, 'INCLUDED' AS value)), transform(filter(split(lower(coalesce(CASE WHEN upper(trim(p_excluded_areas)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_excluded_areas END, '')), '[ ,;]+'), x -> x <> ''), x -> struct(x AS key, 'EXCLUDED' AS value)),
                                    transform(filter(split(lower(coalesce(CASE WHEN upper(trim(p_unknown_areas)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_unknown_areas END, '')), '[ ,;]+'), x -> x <> ''), x -> struct(x AS key, 'UNKNOWN' AS value)), transform(filter(split(lower(coalesce(CASE WHEN upper(trim(p_not_applicable_areas)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_not_applicable_areas END, '')), '[ ,;]+'), x -> x <> ''), x -> struct(x AS key, 'NOT_APPLICABLE' AS value)))),
  'region', coalesce(upper(replace(CASE WHEN upper(trim(p_region)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_region END, '-', '_')), 'US_EAST_1'),
  'processing', CASE WHEN CASE WHEN upper(trim(p_workload_type)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_workload_type END IS NOT NULL OR CASE WHEN upper(trim(p_component_id)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_component_id END IS NOT NULL OR p_quantity IS NOT NULL
        OR p_runtime_hours_low IS NOT NULL OR p_runtime_hours_expected IS NOT NULL OR p_runtime_hours_high IS NOT NULL
        OR p_runs_per_month IS NOT NULL OR p_dbu_per_hour IS NOT NULL OR CASE WHEN upper(trim(p_latency_requirement)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_latency_requirement END IS NOT NULL
        OR CASE WHEN upper(trim(p_streaming_mode)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_streaming_mode END IS NOT NULL OR p_requires_gpu IS NOT NULL OR p_requires_custom_runtime IS NOT NULL
        OR p_requires_custom_networking IS NOT NULL OR CASE WHEN upper(trim(p_pattern)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_pattern END IS NOT NULL THEN array(named_struct(
      'component_id', coalesce(CASE WHEN upper(trim(p_component_id)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_component_id END, 'ADHOC-C01'), 'name', coalesce(initcap(replace(lower(p_workload_type), '_', ' ')), 'Workload'), 'workload_type', upper(p_workload_type),
      'pattern', upper(CASE WHEN upper(trim(p_pattern)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_pattern END),
      'quantity', p_quantity,
      'runtime_hours_low', coalesce(p_runtime_hours_low, p_runtime_hours_expected),
      'runtime_hours_expected', coalesce(p_runtime_hours_expected, p_runtime_hours_low, p_runtime_hours_high),
      'runtime_hours_high', coalesce(p_runtime_hours_high, p_runtime_hours_expected),
      'runs_per_month', p_runs_per_month,
      'dbu_per_hour', CASE WHEN p_dbu_per_hour IS NOT NULL THEN map('LOW', p_dbu_per_hour, 'EXPECTED', p_dbu_per_hour, 'HIGH', p_dbu_per_hour, 'STRESS', p_dbu_per_hour) END,
      'dbu_per_hour_basis', CASE WHEN p_dbu_per_hour IS NOT NULL THEN 'TEAM_SUPPLIED_DBU_PER_HOUR' END,
      'latency_requirement', upper(CASE WHEN upper(trim(p_latency_requirement)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_latency_requirement END), 'streaming_mode', upper(CASE WHEN upper(trim(p_streaming_mode)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_streaming_mode END),
      'requires_gpu', p_requires_gpu, 'requires_custom_runtime', p_requires_custom_runtime,
      'requires_custom_networking', p_requires_custom_networking)) END,
  'sql', CASE WHEN p_concurrent_users IS NOT NULL OR p_total_users IS NOT NULL OR p_working_days_per_month IS NOT NULL OR CASE WHEN upper(trim(p_sql_component_id)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_sql_component_id END IS NOT NULL THEN named_struct(
      'component_id', coalesce(CASE WHEN upper(trim(p_sql_component_id)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_sql_component_id END, 'ADHOC-SQL'), 'name', 'SQL reporting', 'concurrent_users', p_concurrent_users,
      'total_users', p_total_users, 'working_days_per_month', coalesce(p_working_days_per_month, 22)) END,
  'transfer', CASE WHEN coalesce(p_daily_gb_low, p_daily_gb_expected, p_daily_gb_high, p_initial_transfer_gb, p_transfer_days_per_month) IS NOT NULL THEN named_struct(
      'daily_gb_low', coalesce(p_daily_gb_low, p_daily_gb_expected), 'daily_gb_expected', p_daily_gb_expected,
      'daily_gb_high', coalesce(p_daily_gb_high, p_daily_gb_expected),
      'transfer_days_per_month', coalesce(p_transfer_days_per_month, 22), 'initial_transfer_gb', p_initial_transfer_gb) END,
  'storage', CASE WHEN coalesce(p_retained_tb, p_files_per_day, p_encrypted_files_per_day, p_kms_keys, p_s3_read_requests_per_file,
                               p_s3_write_requests_per_file, p_kms_requests_per_encrypted_file, p_storage_days_per_month) IS NOT NULL THEN named_struct(
      'retained_tb', p_retained_tb, 'files_per_day', p_files_per_day, 'encrypted_files_per_day', coalesce(p_encrypted_files_per_day, 0.0),
      'kms_keys', coalesce(p_kms_keys, 0.0), 's3_read_requests_per_file', p_s3_read_requests_per_file, 'days_per_month', coalesce(p_storage_days_per_month, 30),
      's3_write_requests_per_file', coalesce(p_s3_write_requests_per_file, 1.0),
      'kms_requests_per_encrypted_file', coalesce(p_kms_requests_per_encrypted_file, 1.0),
      'request_assumptions_confirmed', coalesce(p_request_assumptions_confirmed, false)) END,
  'model_endpoints', CASE WHEN CASE WHEN upper(trim(p_model)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_model END IS NOT NULL OR CASE WHEN upper(trim(p_model_component_id)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_model_component_id END IS NOT NULL OR p_calls_per_day IS NOT NULL
        OR p_input_tokens_low IS NOT NULL OR p_input_tokens_expected IS NOT NULL OR p_input_tokens_high IS NOT NULL
        OR p_output_tokens_low IS NOT NULL OR p_output_tokens_expected IS NOT NULL OR p_output_tokens_high IS NOT NULL THEN array(named_struct(
      'component_id', coalesce(CASE WHEN upper(trim(p_model_component_id)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_model_component_id END, 'ADHOC-MODEL-01'), 'model', p_model, 'role', 'Model API', 'calls_per_day', p_calls_per_day, 'serving_mode', coalesce(upper(CASE WHEN upper(trim(p_serving_mode)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_serving_mode END), 'PAY_PER_TOKEN'),
      'input_tokens_low', p_input_tokens_low, 'input_tokens_expected', p_input_tokens_expected, 'input_tokens_high', p_input_tokens_high,
      'output_tokens_low', p_output_tokens_low, 'output_tokens_expected', p_output_tokens_expected, 'output_tokens_high', p_output_tokens_high)) END,
  'one_time_model_jobs', CASE WHEN CASE WHEN upper(trim(p_one_time_model)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_one_time_model END IS NOT NULL OR CASE WHEN upper(trim(p_one_time_component_id)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_one_time_component_id END IS NOT NULL
        OR CASE WHEN upper(trim(p_one_time_description)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_one_time_description END IS NOT NULL OR p_one_time_input_tokens_low IS NOT NULL OR p_one_time_input_tokens_high IS NOT NULL
        OR p_one_time_output_tokens_low IS NOT NULL OR p_one_time_output_tokens_high IS NOT NULL OR p_one_time_api_calls IS NOT NULL
        THEN array(named_struct(
      'component_id', coalesce(CASE WHEN upper(trim(p_one_time_component_id)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_one_time_component_id END, 'ADHOC-ONE-TIME-01'), 'model', p_one_time_model,
      'description', coalesce(CASE WHEN upper(trim(p_one_time_description)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_one_time_description END, 'One-time model job'),
      'input_tokens_low', p_one_time_input_tokens_low, 'input_tokens_high', p_one_time_input_tokens_high,
      'output_tokens_low', p_one_time_output_tokens_low, 'output_tokens_high', p_one_time_output_tokens_high,
      'api_calls', p_one_time_api_calls, 'serving_mode', coalesce(upper(CASE WHEN upper(trim(p_one_time_serving_mode)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_one_time_serving_mode END), 'PAY_PER_TOKEN'))) END))
-- @@
CREATE OR REPLACE FUNCTION __FQ__.dcp_rates_json()
RETURNS STRING
COMMENT 'Internal pricing data assembly for the DCP calculator.'
RETURN
 SELECT to_json(named_struct('as_of',cast(current_date() AS STRING),
 'source','dcp_rate_card (Databricks); aws_pricing_list (AWS)',
 'rows',(SELECT collect_list(named_struct('provider',provider,'service',service,'sku',sku,'unit',unit,'region',region,
 'rate',rate,'status',status,'source',source,'effective_start',effective_start,'effective_end',effective_end,
 'observed_rate',observed_rate,'notes',coalesce(notes,''))) FROM __FQ__.dcp_rate_card WHERE provider <> 'AWS'),
 'aws_rows',(SELECT collect_list(named_struct('service_name',service_name,'region',region,'usage_type',usage_type,
 's3_storage_class',s3_storage_class,'charge_type',charge_type,'price_unit',price_unit,'list_price',list_price,
 'billed_rate',billed_rate,'rate_status',rate_status,'period_start',cast(period_start AS STRING),'period_end',cast(period_end AS STRING),'source_row_id',source_row_id))
 FROM __FQ__.aws_pricing_list WHERE region='us-east-1' AND usage_type IN
 ('USE1-Transferred-Bytes','TimedStorage-ByteHrs','Requests-Tier1','Requests-Tier2','us-east-1-KMS-Requests','us-east-1-KMS-Keys'))))
-- @@
CREATE OR REPLACE FUNCTION __FQ__.dcp_calc_run(p_use_case STRING DEFAULT NULL, p_request STRING DEFAULT NULL, p_overrides STRING DEFAULT NULL)
RETURNS TABLE(use_case_id STRING, result STRING)
COMMENT 'Internal: resolve the workload, prepare pricing and run the DCP calculator. Input: EITHER p_use_case (a loaded use case id or business name, case-insensitive) OR p_request (canonical request JSON; for spreadsheet/prose include _first_estimate=true). Optional p_overrides = JSON what-if map, e.g. ''{"migration_gb": 8000, "retained_storage_tb": 8}'' for a preset use case or dotted paths such as ''{"transfer.daily_gb_high": 12}''.'
RETURN
 WITH p AS (SELECT CASE WHEN upper(trim(p_use_case)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_use_case END AS uc, CASE WHEN upper(trim(p_request)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_request END AS rq, CASE WHEN upper(trim(p_overrides)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_overrides END AS ov),
  req AS (
    SELECT coalesce(get_json_object(p.rq, '$.use_case_id'), 'ADHOC') AS use_case_id, p.rq AS r, p.ov, false AS named FROM p WHERE p.rq IS NOT NULL
    UNION ALL
    SELECT use_case_id, request_json, ov, true FROM (
      SELECT q.use_case_id, q.request_json, p.ov, m.rnk, count(*) OVER (PARTITION BY m.rnk) AS n_at_rank, min(m.rnk) OVER () AS best
      FROM __FQ__.dcp_requests q JOIN p ON p.rq IS NULL
      LATERAL VIEW explode(array(
        CASE WHEN upper(trim(q.use_case_id)) = upper(trim(p.uc)) OR upper(trim(q.use_case_name)) = upper(trim(p.uc)) THEN 1
             WHEN startswith(upper(q.use_case_id), upper(trim(p.uc))) OR startswith(upper(q.use_case_name), upper(trim(p.uc))) THEN 2 END)) m AS rnk
      WHERE m.rnk IS NOT NULL)
    WHERE rnk = best AND n_at_rank = 1)
 SELECT req.use_case_id, __FQ__.dcp_calc(req.r,
 __FQ__.dcp_rates_json(),
 req.ov,req.named) AS result FROM req
-- @@
CREATE OR REPLACE FUNCTION __FQ__.dcp_check_inputs(p_use_case STRING DEFAULT NULL, p_request STRING DEFAULT NULL, p_overrides STRING DEFAULT NULL)
RETURNS TABLE(use_case_id STRING, status STRING, section STRING, component_id STRING, field STRING, issue STRING, blocking BOOLEAN,
              expected STRING, received STRING, question STRING)
COMMENT 'Validate before totals; READY permits dcp_calc_totals with identical JSON. p_request is a JSON object string, passed by name; omit unused parameters. Prose/rows use _first_estimate=true; omitted quantities receive audited source-calculator defaults then supplemental baselines, generated identities never need questions, unspecified areas stay UNKNOWN. Explicit null, invalid numbers, unsupported choices and conflicts remain unresolved; never replace them. Do not use legacy dcp_request for first estimates. Return prose, not validation rows.
Approved conversational translations (not relaxed calculator validation): request_id -> use_case_id; if both differ retain use_case_id and preserve request_id in metadata.original_identifiers. Uppercase exact processing workload enum matches. runtime_hours LOW/EXPECTED/HIGH -> runtime_hours_low/expected/high. datasync -> transfer; s3_kms -> storage; model_api -> model_endpoints. Conflicting aliases or runtime values require clarification. Status-only wrappers (including singleton sql list and one_time_model_jobs object) -> identical _areas state; preserve inactive IDs in metadata.original_inactive_component_ids, omit inactive singleton sections/use empty lists for inactive list sections. Never reconfirm explicit exclusions. Scalar dbu_per_hour requires confirmation of scenario applicability before expansion to a map.
Model rows: requests/day -> calls_per_day; per-call input/output tokens -> scenario token fields (single explicit quantity constant across scenarios). Monthly token TOTALS -> one aggregate call with calls_per_day=1, model_days_per_month=1; daily totals -> one aggregate call/day; preserve original units in metadata. One-time job bounds are total job tokens, never multiplied by calls/days. Never double-count aggregate tokens or silently price unsupported cache discounts. Exact supported model registry only.
RAG with daily API volume but no supplied model/token facts: use _model_planning={"profile":"RAG_REFERENCE_V1","api_calls_per_day":<volume>,"include_initial_indexing":<boolean>} and _first_estimate=true, omitting explicit model components. Include initial indexing when mentioned, requested conditionally, or RAG indexing frequency is unspecified; disclose the assumed initial full-corpus run separately from recurring queries. User requests/day may represent total API calls only as an explicit hypothetical assumption, not measured fact. Never discard supplied models/tokens to activate this profile. Adapter expands source role/model/token/corpus defaults with LOW confidence; dcp_calc_details returns full assumptions. Do not memorize model weights, prices or sample dollar results.'
RETURN
  WITH p AS (SELECT CASE WHEN upper(trim(p_use_case)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_use_case END AS uc, CASE WHEN upper(trim(p_request)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_request END AS rq, CASE WHEN upper(trim(p_overrides)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_overrides END AS ov),
  req AS (
    SELECT coalesce(get_json_object(p.rq, '$.use_case_id'), 'ADHOC') AS use_case_id, p.rq AS r, p.ov, false AS named FROM p WHERE p.rq IS NOT NULL
    UNION ALL
    SELECT use_case_id, request_json, ov, true FROM (
      SELECT q.use_case_id, q.request_json, p.ov, m.rnk, count(*) OVER (PARTITION BY m.rnk) AS n_at_rank, min(m.rnk) OVER () AS best
      FROM __FQ__.dcp_requests q JOIN p ON p.rq IS NULL
      LATERAL VIEW explode(array(
        CASE WHEN upper(trim(q.use_case_id)) = upper(trim(p.uc)) OR upper(trim(q.use_case_name)) = upper(trim(p.uc)) THEN 1
             WHEN startswith(upper(q.use_case_id), upper(trim(p.uc))) OR startswith(upper(q.use_case_name), upper(trim(p.uc))) THEN 2 END)) m AS rnk
      WHERE m.rnk IS NOT NULL)
    WHERE rnk = best AND n_at_rank = 1),
  chk AS (SELECT req.use_case_id, from_json(__FQ__.dcp_check(req.r, req.ov, req.named),
                 'struct<status:string,issues:array<struct<section:string,component_id:string,field:string,issue:string,blocking:boolean,expected:string,received:string,question:string>>>') AS j
          FROM req)
  SELECT chk.use_case_id, chk.j.status, i.section, i.component_id, i.field, i.issue, i.blocking, i.expected, i.received, i.question
  FROM chk LATERAL VIEW OUTER explode(chk.j.issues) x AS i
  UNION ALL
  SELECT p.uc, 'UNKNOWN_USE_CASE', 'request', NULL, 'p_use_case', 'UNKNOWN_USE_CASE', true, 'a loaded use case id or name', p.uc,
         'No single loaded use case matches this name. Which use case is it (SELECT use_case_id, use_case_name FROM __FQ__.dcp_requests)?'
  FROM p WHERE p.rq IS NULL AND NOT EXISTS (SELECT 1 FROM req)
-- @@
CREATE OR REPLACE FUNCTION __FQ__.dcp_calc_totals(p_use_case STRING DEFAULT NULL, p_request STRING DEFAULT NULL, p_overrides STRING DEFAULT NULL)
RETURNS TABLE(use_case_id STRING, use_case_name STRING, scenario STRING, scenario_label STRING, recurring_monthly_usd DOUBLE, core_monthly_usd DOUBLE,
              annual_usd DOUBLE, one_time_usd DOUBLE, first_year_usd DOUBLE, databricks_dbu DOUBLE, databricks_usd DOUBLE, aws_usd DOUBLE,
              pending_items INT, pending_detail STRING, status STRING, area_states STRING, confidence STRING, confidence_reason STRING, request_status STRING, errors STRING, next_step STRING,
              calculator_version STRING, rate_card_source STRING, disclaimer STRING)
COMMENT 'CALL ONLY AFTER dcp_check_inputs has returned READY for the same request, or for a named preset use case (p_use_case). For new requests validate first with dcp_check_inputs using identical canonical JSON. Spreadsheet/prose uses _first_estimate=true: omitted scenarios default LOW/EXPECTED/HIGH/STRESS while explicit scenario subsets are preserved; missing quantities receive audited defaults, unknown areas stay pending, generated identities never require a question. Present returned priced-area subtotal first; disclose defaults and confidence, then refinement questions. Do not use dcp_request for this flow. DCP CALCULATOR - totals by scenario (LOW / EXPECTED / HIGH / STRESS): recurring_monthly_usd (all-in monthly), core_monthly_usd (processing + SQL + recurring DataSync), annual (Year 2 on), one-time, first year, Databricks DBU and USD, AWS USD, pending count and pending_detail (each PENDING item and why - always report it), status (COMPLETE or PARTIAL_PENDING_INPUTS), area_states (each calculator area: INCLUDED, EXCLUDED, UNKNOWN or NOT_APPLICABLE - always report EXCLUDED / UNKNOWN areas as not estimated), confidence. request_status NEEDS_INPUT + errors when inputs must be supplied or corrected first, and next_step = exactly how to make the next call with the user''s answers; REJECTED + errors when validation fails. Show the numbers exactly as returned. Input: EITHER p_use_case (a loaded use case id or business name, case-insensitive) OR p_request (canonical request JSON; for spreadsheet/prose include _first_estimate=true). Optional p_overrides = JSON what-if map, e.g. ''{"migration_gb": 8000, "retained_storage_tb": 8}'' for a preset use case or dotted paths such as ''{"transfer.daily_gb_high": 12}''.'
RETURN
  WITH jj AS (SELECT r.use_case_id, from_json(r.result, 'struct<status:string,errors:array<string>,header:struct<calculator_version:string,use_case_id:string,use_case_name:string,generated_at:string,rate_card_source:string,rate_card_as_of:string>,totals:array<struct<scenario:string,label:string,recurring_monthly_usd:double,core_monthly_usd:double,annual_usd:double,one_time_usd:double,first_year_usd:double,databricks_dbu:double,databricks_usd:double,aws_usd:double,pending_items:int,status:string>>,line_items:array<struct<scenario:string,component_id:string,engine:string,description:string,quantity:double,unit:string,rate:double,rate_status:string,rate_source:string,cost_usd:double,recurrence:string,treatment:string,evidence:string,basis:string,formula:string,warnings:string>>,compute_decisions:array<struct<component_id:string,selected:string,alternative:string,score:int,confidence:string,status:string,sku:string,eligible:string,streaming_decision:string>>,confidence:struct<rating:string,reference_scenario:string,planning_assumption_share:double,range_derived_share:double,reason:string>,pending:array<struct<component_id:string,reason:string>>,assumptions:array<string>,warnings:array<string>,scope:struct<included:array<string>,excluded:array<string>,rates_used:array<string>>,areas:array<struct<area:string,state:string>>,next_step:string,notes:array<string>,summary:string,disclaimer:string>') AS j FROM __FQ__.dcp_calc_run(p_use_case, p_request, p_overrides) r)
  SELECT jj.use_case_id, jj.j.header.use_case_name, t.scenario, t.label, t.recurring_monthly_usd, t.core_monthly_usd, t.annual_usd,
         t.one_time_usd, t.first_year_usd, t.databricks_dbu, t.databricks_usd, t.aws_usd, t.pending_items,
         array_join(transform(jj.j.pending, x -> concat(x.component_id, ': ', x.reason)), '; '), t.status,
         array_join(transform(jj.j.areas, x -> concat(x.area, ': ', x.state)), '; '),
         jj.j.confidence.rating, jj.j.confidence.reason, jj.j.status, array_join(jj.j.errors, '; '), replace(jj.j.next_step, '<SCHEMA>.', '__FQ__.'), jj.j.header.calculator_version,
         jj.j.header.rate_card_source, jj.j.disclaimer
  FROM jj LATERAL VIEW OUTER explode(jj.j.totals) x AS t
-- @@
CREATE OR REPLACE FUNCTION __FQ__.dcp_calc_line_items(p_use_case STRING DEFAULT NULL, p_request STRING DEFAULT NULL, p_overrides STRING DEFAULT NULL, p_scenario STRING DEFAULT NULL)
RETURNS TABLE(use_case_id STRING, scenario STRING, component_id STRING, engine STRING, description STRING, quantity DOUBLE, unit STRING,
              rate DOUBLE, rate_status STRING, rate_source STRING, cost_usd DOUBLE, recurrence STRING, treatment STRING, evidence STRING,
              basis STRING, formula STRING, warnings STRING)
COMMENT 'DCP CALCULATOR - line items: one row per priced or pending cost (quantity x rate = cost_usd; PENDING lines have no cost and are not counted). p_scenario filters to LOW / EXPECTED / HIGH / STRESS. Quote rate, rate_status and rate_source from here; never change them. Input: EITHER p_use_case (a loaded use case id or business name, case-insensitive) OR p_request (canonical request JSON; for spreadsheet/prose include _first_estimate=true). Optional p_overrides = JSON what-if map, e.g. ''{"migration_gb": 8000, "retained_storage_tb": 8}'' for a preset use case or dotted paths such as ''{"transfer.daily_gb_high": 12}''.'
RETURN
  SELECT r.use_case_id, l.scenario, l.component_id, l.engine, l.description, l.quantity, l.unit, l.rate, l.rate_status, l.rate_source,
         l.cost_usd, l.recurrence, l.treatment, l.evidence, l.basis, l.formula, l.warnings
  FROM __FQ__.dcp_calc_run(p_use_case, p_request, p_overrides) r
  LATERAL VIEW explode(from_json(r.result, 'struct<status:string,errors:array<string>,header:struct<calculator_version:string,use_case_id:string,use_case_name:string,generated_at:string,rate_card_source:string,rate_card_as_of:string>,totals:array<struct<scenario:string,label:string,recurring_monthly_usd:double,core_monthly_usd:double,annual_usd:double,one_time_usd:double,first_year_usd:double,databricks_dbu:double,databricks_usd:double,aws_usd:double,pending_items:int,status:string>>,line_items:array<struct<scenario:string,component_id:string,engine:string,description:string,quantity:double,unit:string,rate:double,rate_status:string,rate_source:string,cost_usd:double,recurrence:string,treatment:string,evidence:string,basis:string,formula:string,warnings:string>>,compute_decisions:array<struct<component_id:string,selected:string,alternative:string,score:int,confidence:string,status:string,sku:string,eligible:string,streaming_decision:string>>,confidence:struct<rating:string,reference_scenario:string,planning_assumption_share:double,range_derived_share:double,reason:string>,pending:array<struct<component_id:string,reason:string>>,assumptions:array<string>,warnings:array<string>,scope:struct<included:array<string>,excluded:array<string>,rates_used:array<string>>,areas:array<struct<area:string,state:string>>,next_step:string,notes:array<string>,summary:string,disclaimer:string>').line_items) x AS l
  WHERE CASE WHEN upper(trim(p_scenario)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_scenario END IS NULL OR l.scenario = upper(p_scenario)
-- @@
CREATE OR REPLACE FUNCTION __FQ__.dcp_calc_details(p_use_case STRING DEFAULT NULL, p_request STRING DEFAULT NULL, p_overrides STRING DEFAULT NULL)
RETURNS TABLE(use_case_id STRING, section STRING, component_id STRING, item STRING, detail STRING)
COMMENT 'DCP CALCULATOR - explanation: section = SUMMARY (the calculator plain-language summary), CONFIDENCE (rating + reason), PENDING (what could not be priced and why), COMPUTE_DECISION (selected compute, alternative, confidence, status), ASSUMPTION (each non-confirmed input and its basis), WARNING, NOTE, SCOPE_INCLUDED, SCOPE_EXCLUDED, AREA (each calculator area and its state), RATE (rates used and their source), DISCLAIMER, ERROR (validation). Input: EITHER p_use_case (a loaded use case id or business name, case-insensitive) OR p_request (canonical request JSON; for spreadsheet/prose include _first_estimate=true). Optional p_overrides = JSON what-if map, e.g. ''{"migration_gb": 8000, "retained_storage_tb": 8}'' for a preset use case or dotted paths such as ''{"transfer.daily_gb_high": 12}''.'
RETURN
  WITH j AS (SELECT r.use_case_id, from_json(r.result, 'struct<status:string,errors:array<string>,header:struct<calculator_version:string,use_case_id:string,use_case_name:string,generated_at:string,rate_card_source:string,rate_card_as_of:string>,totals:array<struct<scenario:string,label:string,recurring_monthly_usd:double,core_monthly_usd:double,annual_usd:double,one_time_usd:double,first_year_usd:double,databricks_dbu:double,databricks_usd:double,aws_usd:double,pending_items:int,status:string>>,line_items:array<struct<scenario:string,component_id:string,engine:string,description:string,quantity:double,unit:string,rate:double,rate_status:string,rate_source:string,cost_usd:double,recurrence:string,treatment:string,evidence:string,basis:string,formula:string,warnings:string>>,compute_decisions:array<struct<component_id:string,selected:string,alternative:string,score:int,confidence:string,status:string,sku:string,eligible:string,streaming_decision:string>>,confidence:struct<rating:string,reference_scenario:string,planning_assumption_share:double,range_derived_share:double,reason:string>,pending:array<struct<component_id:string,reason:string>>,assumptions:array<string>,warnings:array<string>,scope:struct<included:array<string>,excluded:array<string>,rates_used:array<string>>,areas:array<struct<area:string,state:string>>,next_step:string,notes:array<string>,summary:string,disclaimer:string>') AS j FROM __FQ__.dcp_calc_run(p_use_case, p_request, p_overrides) r)
  SELECT use_case_id, 'SUMMARY', NULL, NULL, j.summary FROM j WHERE j.summary IS NOT NULL
  UNION ALL SELECT use_case_id, 'CONFIDENCE', NULL, j.confidence.rating, j.confidence.reason FROM j WHERE j.confidence IS NOT NULL
  UNION ALL SELECT use_case_id, 'PENDING', p.component_id, NULL, p.reason FROM j LATERAL VIEW explode(j.pending) x AS p
  UNION ALL SELECT use_case_id, 'COMPUTE_DECISION', d.component_id, d.selected,
         concat('alternative ', coalesce(d.alternative, '-'), '; confidence ', d.confidence, '; status ', d.status,
                '; streaming ', d.streaming_decision, '; eligible ', d.eligible) FROM j LATERAL VIEW explode(j.compute_decisions) x AS d
  UNION ALL SELECT use_case_id, 'ASSUMPTION', NULL, NULL, a FROM j LATERAL VIEW explode(j.assumptions) x AS a
  UNION ALL SELECT use_case_id, 'WARNING', NULL, NULL, w FROM j LATERAL VIEW explode(j.warnings) x AS w
  UNION ALL SELECT use_case_id, 'NOTE', NULL, NULL, n FROM j LATERAL VIEW explode(j.notes) x AS n
  UNION ALL SELECT use_case_id, 'SCOPE_INCLUDED', NULL, NULL, s FROM j LATERAL VIEW explode(j.scope.included) x AS s
  UNION ALL SELECT use_case_id, 'SCOPE_EXCLUDED', NULL, NULL, s FROM j LATERAL VIEW explode(j.scope.excluded) x AS s
  UNION ALL SELECT use_case_id, 'RATE', NULL, NULL, s FROM j LATERAL VIEW explode(j.scope.rates_used) x AS s
  UNION ALL SELECT use_case_id, 'AREA', a.area, a.state, NULL FROM j LATERAL VIEW explode(j.areas) x AS a
  UNION ALL SELECT use_case_id, 'ERROR', NULL, NULL, e FROM j LATERAL VIEW explode(j.errors) x AS e
  UNION ALL SELECT use_case_id, 'NEXT_STEP', NULL, NULL, replace(j.next_step, '<SCHEMA>.', '__FQ__.') FROM j WHERE j.next_step IS NOT NULL
  UNION ALL SELECT use_case_id, 'DISCLAIMER', NULL, NULL, j.disclaimer FROM j
-- @@
CREATE OR REPLACE FUNCTION __FQ__.dcp_intake_questions(p_area STRING DEFAULT NULL)
RETURNS TABLE(area STRING, field STRING, type STRING, requirement STRING, default_value STRING, question STRING)
COMMENT 'DCP GUIDED INTAKE - request fields and REQUIRED/DEFAULT/OPTIONAL questions from the calculator schema. p_area is an area id: processing, sql, transfer, storage, model_endpoints, or one_time_model_jobs; use processing for scheduled batch and streaming workloads, not the workload type as p_area. Show defaults to users. Use after discovery or when no facts are provided; dcp_check_inputs returns exact missing-input questions for partially supplied requests.'
RETURN
  SELECT * FROM VALUES
    ('processing', 'workload_type', 'str', 'REQUIRED', NULL, 'Which workload type is it: CONTINUOUS_STREAMING, EVENT_DRIVEN_BATCH, SCHEDULED_BATCH, ML_TRAINING or BATCH_SCORING?'),
    ('processing', 'quantity', 'int', 'DEFAULT', '1', 'How many identical copies of this workload run?'),
    ('processing', 'pattern', 'str', 'DEFAULT', '"TBD"', 'What is the run pattern: CONTINUOUS, SCHEDULED or AS_NEEDED?'),
    ('processing', 'runtime_hours_low', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '1', 'What is the shortest runtime per run, in hours?'),
    ('processing', 'runtime_hours_expected', 'Optional[float]', 'DEFAULT for batch types; not used for CONTINUOUS_STREAMING', '2', 'How many hours does each run take (optionally a low and high)?'),
    ('processing', 'runtime_hours_high', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '3', 'What is the longest runtime per run, in hours?'),
    ('processing', 'runs_per_month', 'Optional[float]', 'DEFAULT for scheduled/scoring/training batch; EVENT_DRIVEN_BATCH uses scenario planning runs; not used for CONTINUOUS_STREAMING', '30', 'How many runs per month?'),
    ('processing', 'dbu_per_hour', 'Optional[Dict[str, float]]', 'OPTIONAL', NULL, 'Is the DBU per hour known (for example from a test run)?'),
    ('processing', 'requires_gpu', 'bool', 'DEFAULT', 'false', 'Does it need GPUs?'),
    ('processing', 'requires_custom_runtime', 'bool', 'DEFAULT', 'false', 'Does it need a custom runtime?'),
    ('processing', 'requires_custom_networking', 'bool', 'DEFAULT', 'false', 'Does it need custom networking?'),
    ('processing', 'declarative_pipeline_preferred', 'bool', 'DEFAULT', 'false', 'Should it run as a declarative (Lakeflow) pipeline?'),
    ('processing', 'streaming_mode', 'str', 'DEFAULT', '"UNCONFIRMED"', 'Is the streaming truly continuous low-latency, or incremental (available-now)?'),
    ('processing', 'latency_requirement', 'str', 'DEFAULT', '"UNCONFIRMED"', 'What latency is needed: seconds, or minutes or more?'),
    ('sql', 'concurrent_users', 'int', 'DEFAULT (omitted only; explicit null remains unknown)', '10', 'How many concurrent SQL users are there?'),
    ('sql', 'working_days_per_month', 'int', 'DEFAULT', '22', 'How many working days per month are the reports used?'),
    ('sql', 'total_users', 'Optional[int]', 'OPTIONAL', NULL, 'How many users in total?'),
    ('transfer', 'daily_gb_low', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '5', 'What is the lowest daily DataSync volume, in GB?'),
    ('transfer', 'daily_gb_expected', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '10', 'How many GB move through DataSync per day (0 if there is only a one-time migration)?'),
    ('transfer', 'daily_gb_high', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '15', 'What is the highest daily DataSync volume, in GB?'),
    ('transfer', 'transfer_days_per_month', 'int', 'DEFAULT', '22', 'On how many days per month does data move?'),
    ('transfer', 'initial_transfer_gb', 'Optional[float]', 'OPTIONAL', NULL, 'Is there a one-time migration, and how many GB?'),
    ('storage', 'retained_tb', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '2', 'How many TB are retained in S3?'),
    ('storage', 'files_per_day', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '100', 'How many files are written to S3 per day?'),
    ('storage', 'encrypted_files_per_day', 'float', 'DEFAULT', '0.0', 'How many files per day are encrypted with KMS?'),
    ('storage', 'kms_keys', 'float', 'DEFAULT', '0.0', 'How many customer-managed KMS keys?'),
    ('storage', 'days_per_month', 'int', 'DEFAULT', '30', 'On how many days per month are files written?'),
    ('storage', 's3_write_requests_per_file', 'Optional[float]', 'DEFAULT', '1.0', 'How many S3 write requests are made per file?'),
    ('storage', 's3_read_requests_per_file', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '1', 'How many times is each file read?'),
    ('storage', 'kms_requests_per_encrypted_file', 'Optional[float]', 'DEFAULT', '1.0', 'How many KMS requests are made per encrypted file?'),
    ('storage', 'request_assumptions_confirmed', 'bool', 'DEFAULT', 'false', 'Are the S3 / KMS requests-per-file values confirmed?'),
    ('model_endpoints', 'model', 'str', 'REQUIRED', NULL, 'Which model is called?'),
    ('model_endpoints', 'calls_per_day', 'float', 'DEFAULT (omitted only; explicit null remains unknown)', '100', 'How many model calls are made per day?'),
    ('model_endpoints', 'input_tokens_low', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '500', 'What is the low input token count?'),
    ('model_endpoints', 'input_tokens_expected', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '1000', 'How many input tokens per call (or a low and high)?'),
    ('model_endpoints', 'input_tokens_high', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '1500', 'What is the high input token count?'),
    ('model_endpoints', 'output_tokens_low', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '100', 'What is the low output token count?'),
    ('model_endpoints', 'output_tokens_expected', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '200', 'How many output tokens per call (or a low and high)?'),
    ('model_endpoints', 'output_tokens_high', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '300', 'What is the high output token count?'),
    ('model_endpoints', 'serving_mode', 'str', 'DEFAULT', '"PAY_PER_TOKEN"', 'Is the model billed pay-per-token?'),
    ('one_time_model_jobs', 'model', 'str', 'REQUIRED', NULL, 'Which model is called?'),
    ('one_time_model_jobs', 'input_tokens_low', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '500', 'What is the low input token count?'),
    ('one_time_model_jobs', 'input_tokens_high', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '1500', 'What is the high input token count?'),
    ('one_time_model_jobs', 'output_tokens_low', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '100', 'What is the low output token count?'),
    ('one_time_model_jobs', 'output_tokens_high', 'Optional[float]', 'DEFAULT (omitted only; explicit null remains unknown)', '300', 'What is the high output token count?'),
    ('one_time_model_jobs', 'api_calls', 'Optional[float]', 'OPTIONAL', NULL, 'How many API calls does the one-time job make?'),
    ('one_time_model_jobs', 'serving_mode', 'str', 'DEFAULT', '"PAY_PER_TOKEN"', 'Is the model billed pay-per-token?')
    AS v(area, field, type, requirement, default_value, question)
  WHERE CASE WHEN upper(trim(p_area)) IN ('', 'NULL', 'NONE', 'N/A') THEN NULL ELSE p_area END IS NULL OR area = lower(trim(p_area))
