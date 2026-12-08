# Account-price fallback policy

The rate refresh selects matching AWS/USD/DBU prices from the configured system billing table. It does not read a different account, cloud, currency or unrelated SKU to manufacture a price.

Selection order:

1. Active region-specific SKU.
2. Active generic SKU for the same product.
3. Latest expired region-specific SKU.
4. Latest expired generic SKU for the same product.

Expired records are ordered by latest end time, then latest start time. Future prices are excluded. Identical-price duplicates can resolve to one record; conflicting prices at the preferred priority remain PENDING. There is no fallback to a source-code seed rate.

Only active region-specific account prices are GOVERNED. Generic or expired matches are REFERENCE_ONLY and their notes identify the selected SKU, original validity timestamps and fallback reason. The refreshed rate card is a calculation snapshot: source expiry is retained in notes rather than blocking explicitly authorized historical-rate calculations. The calculator marks results using fallback line items LOW confidence and provisional, not governed. Genie must disclose that basis prominently. Unused fallback rates do not change the estimate classification.

The same selection logic supports LIST_PRICES for testing; list prices are never governed. Existing setup and daily refresh both embed calculator/rate_refresh.py. AWS pricing-table behavior is unchanged.

## Validation

Run local tests:

```bash
python3 -m unittest discover -s tests -q
```

Run SQL selection fixtures on a configured agent warehouse (read-only; does not change billing data, rate cards or agent configuration):

```bash
python3 regression/validate_price_selection.py --profile fevm-naren --space-id 01f1dec23c071fe68b29cab8c42f3fe8
```

The fevm validation target retains LIST_PRICES because no account-price rows are available there. Account-price selection is tested with SQL fixtures; deployed UC calculation and Genie disclosure are checked using clearly marked temporary fixture rates, restored after validation. Real account-price behavior must also be checked in the destination environment with populated account prices.

## Presentation instruction justification

The instruction requires Genie to state “Provisional estimate — not a governed estimate” and identify returned fallback reasons and source validity dates. Selection and status are enforced in functions; text instructions cover only how the conversational response explains their returned evidence. Validate that label against calculator output, including expired and generic cases, and ensure active account rates are not mislabeled.

## Compute support boundary

A resolved generic rate does not enable an unsupported calculation path. Custom-runtime processing currently selects CLASSIC_JOBS_COMPUTE, which the source calculator leaves pending for additional DBU/infrastructure cost inputs. This update resolves generic rate lookup; it does not invent those missing classic-compute costs.
