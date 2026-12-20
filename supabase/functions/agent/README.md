# `agent` Edge Function — voice food logging (T-333, ADR-115)

Lets an external voice agent (Muse) log diary foods without opening the app:
_"add the avocado toast to today's breakfast"_.

## How the account is referenced (no email anywhere)

The app supports multiple Google accounts; the token is what picks one:

1. While signed in with the account to use, mint a token:
   `select * from create_agent_token('Muse', null, null);` (name is a free label
   — never put an email in it; optional expiry and scopes).
2. The RPC binds the token row **server-side** to `auth.uid()`, i.e. the
   `auth.users.id` UUID of that account, and returns the plaintext token
   (`af_agent_...`) exactly once. Only its SHA-256 hash is stored.
3. The agent stores **only the PAT** (in its own vault). It never receives or
   stores the email, and it never even learns the user id: every request
   presents the PAT, this function hashes it, looks the row up and derives the
   user from the row. A `user_id` in the request body is ignored, and no
   response contains an email or a user id.
4. Revoke any time with `revoke_agent_token(id)`; inspect with
   `list_agent_tokens()` (never returns hashes). Max five active tokens.

A leaked token can only run the operations below for that one account. It cannot
read workouts, health data or the profile, and it is not a Google/Supabase
session.

## Contract

`POST /functions/v1/agent`, header `Authorization: Bearer af_agent_...`, JSON
body with an `operation`. `verify_jwt = false` because the PAT is not a Supabase
session JWT; this function authenticates itself.

| Operation     | Scope          | Body                                                                                                                                                                                | Result                                                                                                                                                                                                                                                            |
| ------------- | -------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `search`      | `food:search`  | `query`, `limit?` (1–25)                                                                                                                                                            | `{ comidas: [...], foods: [...] }` — saved comidas and already-registered foods (personal + previously logged OFF), ranked exact > prefix > substring, then most used; foods carry portions, `last_amount`, `use_count`; comidas carry `item_count`, `total_kcal` |
| `log_food`    | `food:log`     | `food_id`, `date`, `meal_slot_code` (`breakfast`/`lunch`/`snack`/`dinner`) or `meal_slot_id` or `meal_slot_label`, `amount`, `portion_label?`, `cooking_method?`, `idempotency_key` | `{ entry, meal_totals, day_totals }`                                                                                                                                                                                                                              |
| `log_comida`  | `food:log`     | `template_id`, `date`, meal slot selector (optional: falls back to the comida's suggested slot), `idempotency_key`                                                                  | `{ group_id, group_name, entries, meal_totals, day_totals }`                                                                                                                                                                                                      |
| `undo`        | `food:undo`    | `entry_ids` and/or `group_id`, `idempotency_key`                                                                                                                                    | `{ deleted, entry_ids }` — only entries the agent created (`created_via = 'agent'`)                                                                                                                                                                               |
| `day_summary` | `food:summary` | `date`                                                                                                                                                                              | `{ date, meals: [{ meal_slot_id, code, label, entries, totals }], totals }`                                                                                                                                                                                       |

Success: `200 { operation, result }` (plus `idempotent_replay: true` on a
replay). Errors: `{ error: { code, message } }` — 400 `INVALID_INPUT`, 401
`UNAUTHORIZED` (missing/invalid/revoked/expired token), 403 `FORBIDDEN` (missing
scope), 404 `FOOD_NOT_FOUND` (food/comida/meal slot), 409 `CONFLICT`
(idempotency key reused with a different request), 413 `PAYLOAD_TOO_LARGE`, 429
`QUOTA_EXCEEDED` (over 60 operations/minute per token), 500 `INTERNAL`.

Mutations require an `idempotency_key` (8–128 chars, unique per intended action,
e.g. a UUID per voice command). Idempotency is atomic in SQL (`agent_mutate`):
the audit claim, the mutation and the stored response commit in one transaction,
so a retry can never duplicate an entry and never stays blocked — there is no
in-progress state. Replaying the same key with the same request returns the
stored response; reusing the key with a different request is a 409; a failed
mutation stores no claim, so the same key may be retried.

`date` is intentionally not restricted to today ±1 (unlike
`apply_meal_defaults`): backfilling a forgotten meal by voice ("yesterday I
had…") is a core use case, and the token can only write its own account's diary.
A saved comida containing another user's personal food fails loudly instead of
logging a partial comida.

Snapshot math, comida grouping and cooking impact are exactly the diary's
(`apply_meal_defaults`): tenths rounding, `cooking_impact` for gram foods,
millilitre foods always raw. Agent entries appear in the app on the next diary
refresh (no Realtime sync).

## Pieces

- Migration `20270208100000_agent_food_logging.sql`: `agent_tokens`,
  `agent_audit_log` (audit + idempotency), `food_log_entries.created_via`, token
  RPCs, and the service-role-only `agent_*` operation functions.
- `handler.ts`: pure contract/validation/scopes, unit-tested with fakes;
  mutations dispatch to the atomic `agent_mutate` RPC. `index.ts`: PAT lookup
  - audit/RPC wiring over one reused secret-key client.
- Token management UI in the Android app is a follow-up; RPCs work today from
  any authenticated session.
