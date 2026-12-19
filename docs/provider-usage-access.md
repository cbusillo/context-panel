# Provider Usage Access Research

Last verified: 2026-07-28.

## Summary

Context Panel should model two different worlds:

- API/provider-console usage, where official usage APIs, cost APIs, quota APIs,
  rate-limit headers, or Cloud Monitoring data can provide real measurements.
- Consumer chat subscription usage, where providers often expose limits and reset
  timing in product UI but do not expose a stable public API for the underlying
  percent or token pressure.

The OpenAI account use case needs special treatment. For ChatGPT-style weekly
subscription limits, current product surfaces have moved away from a visible
message counter. Context Panel should model OpenAI usage as percent or token
pressure over reset windows: multiple OpenAI accounts, reset windows, observed
usage pressure, burn-rate history, and a clear answer to "am I safe to turn on
fast mode?"

## Forecast Requirement

The app should answer these questions for each account and across all enabled
accounts:

- How much usable allowance remains before reset?
- At my current pace, will I run out before the weekly reset?
- If I turn on fast mode now, how long can I leave it on safely?
- Which account should I use next if one account is close to its limit?

Recommended model:

- `LimitWindow`: provider, account, bucket, unit, limit, used or remaining,
  reset time, reset policy, and confidence.
- `UsageObservation`: sampled value, source, timestamp, and confidence.
- `BurnProfile`: observed standard-mode and fast-mode usage rate over recent
  windows.
- `Forecast`: projected use through reset, estimated runway, recommended mode,
  and confidence.

Recommended safe-mode rule:

```text
safe_fast_mode = projected_fast_usage_until_reset + reserve <= remaining
```

Where `reserve` is a user-configurable safety buffer. The widget should say
"safe", "safe for about N hours", "save fast mode", or "needs calibration"
instead of pretending an estimate is exact.

## Provider Matrix

| Provider surface                              | Official data available                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                | Reset/limit signal                                                                                                                                                                                                     | Multi-login shape                                                                                                                               | V1 recommendation                                                                                                                                                                                                                                                                                                                                          | Confidence                                                                                                                                                                                                        |
| --------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| OpenAI API organizations                      | Usage API, Costs API, and rate-limit headers. Usage can be grouped by project, user, API key, model, batch, and service tier depending on endpoint.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                    | API rate limits expose remaining requests/tokens and reset headers; monthly usage limits are organization/project concerns.                                                                                            | One connected API organization/project per credential. Multiple credentials/accounts should be supported.                                       | Support API org usage as an official adapter using admin or sufficiently privileged API keys.                                                                                                                                                                                                                                                              | High                                                                                                                                                                                                              |
| OpenAI ChatGPT accounts                       | No stable public API found for general personal ChatGPT subscription pressure outside Codex. Current product surfaces no longer present a simple message counter; the useful automated signal found so far is percent-used pressure for Codex/Fast Mode.                                                                                                                                                                                                                                                                                                                                                                               | Weekly and short rolling reset windows matter. Codex/Fast Mode exposes live percent-used windows through the Codex backend usage endpoint.                                                                             | Multiple ChatGPT accounts are core. Each account needs its own reset window, plan, mode, percent/token pressure, and local observation history. | For Codex/Fast Mode, use the live Codex usage endpoint. For non-Codex ChatGPT surfaces, keep manual/assisted observations and forecast confidence until a clean provider signal exists.                                                                                                                                                                    | High for Codex percent windows; medium for visible reset clues; low for non-Codex automation                                                                                                                      |
| Anthropic API organizations                   | Usage and Cost API can report message usage and costs by time bucket, model, workspace, API key, service tier, context window, geo, and beta fast-mode speed. API responses include rate-limit headers with remaining and reset values.                                                                                                                                                                                                                                                                                                                                                                                                | API rate limits use token bucket behavior; monthly spend limits exist by tier.                                                                                                                                         | Organization/workspace/API-key credentials. Multiple organizations and workspaces should be supported.                                          | Support official API usage/cost adapter. Capture fast-mode dimensions where available.                                                                                                                                                                                                                                                                     | High                                                                                                                                                                                                              |
| Claude subscriptions and Claude Code seats    | Context Panel-owned Claude OAuth credentials can call `/api/oauth/usage` and return subscription utilization windows such as five-hour, seven-day, Opus, Sonnet, and OAuth-app buckets. Claude Code status-line JSON, local stats, transcripts, `ccusage`, Claude Code Keychain items, and Claude Desktop/web session storage are not runtime data sources.                                                                                                                                                                                                                                                                            | OAuth usage windows report percent utilization and may include reset timestamps. Missing windows or reset fields remain explicit unknowns rather than being filled from Claude Code local caches.                      | Multiple Claude accounts/seats are possible, but account connection should be conservative.                                                     | Use only Context Panel's Claude OAuth connector for automated Claude subscription refresh. Store Context Panel-owned OAuth tokens in Keychain, refresh them in the app/background agent, and persist normalized limit snapshots. Do not read Claude Code auth, Keychain, status-line caches, `ccusage`, raw transcripts, prompts, or conversation JSONL.   | High for OAuth-reported usage windows; unknown fields stay unknown                                                                                                                                                |
| Google Antigravity | AGY Stop hooks deliver the successful `/usage` command JSON directly. | Each bucket reports its own remaining fraction and reset; readings are event-driven. | One active AGY CLI login at a time; no concurrent-profile claim. | Guided hook setup targets the signed refresh agent, which validates and persists only sanitized quota and immediately publishes the Google reading. The status line adds the signed-in email, kept only in the Keychain as Google's shared identity. No AGY login or private endpoint access. | Project-hook proof on AGY 1.4.7 covers headless Stop and non-recursive `/usage`; unsupported or malformed output preserves the last observation. |
| Google Gemini API / Google AI Studio projects | AI Studio and Cloud Billing show usage. Gemini API rate limits are project-scoped, not API-key-scoped. Service Usage API lists quota limits; Cloud Monitoring exposes quota usage metrics; Cloud Billing export to BigQuery provides detailed cost/usage data.                                                                                                                                                                                                                                                                                                                                                                         | Rate limits are RPM, input TPM, and RPD, with model/tier variation. RPD quotas reset at midnight Pacific time.                                                                                                         | Google project is the natural account boundary. Multiple Google accounts/projects should be supported.                                          | Support Google API projects after OAuth/service-account design. Use Service Usage for limits, Cloud Monitoring for quota usage, and optional Billing export for cost history.                                                                                                                                                                              | Medium-high, but setup is heavier                                                                                                                                                                                 |
| Google consumer Gemini app subscriptions      | No stable public API for personal Gemini app subscription allowance was found in this pass.                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                                            | Provider UI likely remains source of truth, and current public help describes 5-hour refreshes until a weekly limit is reached.                                                                                        | Multiple Google accounts may matter, but automation risk is high.                                                                               | Defer direct Gemini Apps automation for v1 unless a supported API emerges, but keep the shared Google/Gemini display model able to show 5-hour, daily, weekly, or unknown windows.                                                                                                                                                                         | Low for automation; high for the documented need to avoid daily-only Gemini copy                                                                                                                                  |

## OpenAI Fast-Mode Forecasting

For the user's immediate OpenAI need, the best product path is a live Codex
percent-window connector backed by an honest local predictor:

1. Add each OpenAI account separately.
2. Record plan and relevant buckets, such as Codex/Fast Mode weekly and
   five-hour windows.
3. Fetch current percent-used pressure and reset times when the Codex endpoint
   is available.
4. Capture reset time from the UI when no endpoint signal exists, or let the
   user enter it.
5. Start a local usage ledger from the moment Context Panel is installed.
6. Estimate standard and fast-mode burn rates in percent or tokens per hour
   from local usage history.
7. Recommend when to enable fast mode only when the forecast has enough margin.

The widget should make confidence visible while staying glanceable. Prefer
short instrument-style labels and numbers over advisory sentences. Good copy
examples:

- `Fast mode limited`
- `1.4%/h active · fast lasts ~2d`
- `reset Sat 4:12 PM (2d 21h)`
- `pace unknown`

## OpenAI Usage Compatibility

The OpenAI usage parser treats an unrecognized `rate_limit_reached_type.type`
value as unknown without discarding otherwise valid limits or credits. If the
outer field is absent or null, it remains absent; any malformed present field,
including an object with a missing, null, or malformed nested type, degrades to
the explicit unknown state.

When the usage read says Codex is blocked now, the account's Codex limits show
Limited even if their window percentages are low. This follows the open-source
Codex client: a recognized `rate_limit_reached_type` (for example
`workspace_owner_credits_depleted`), `spend_control.reached`, or
`rate_limit.allowed` false without usable credits blocks usage. An unknown
reached type does not, and `limit_reached` is not used. The block is
account-wide, so model-specific limits show Limited too. A blocked read with no
windows at all has no limit to mark and stays Unknown. When a Codex window is
fully used but Codex does not block usage because usage credits cover it, the
account keeps the access state Claude uses for paid fallback, with the
used-up window's reset. OpenAI usage credits are granted, not billed, so every
surface says "using usage credits" for it, while Claude's billed extra usage
keeps its paid wording. A failed
read keeps the usage credits read with the limits it keeps, and duplicate
reports of one account keep the credits either of them read.

## OpenAI Reset Credits

The verified OpenAI Codex read contract exposes an account-level summary under
the exact `/backend-api/wham/usage` key `rate_limit_reset_credits`. Context
Panel treats `available_count` as the authoritative inventory count, ignores
unknown sibling fields, and clamps only that count at zero. Reset credits remain
an account entitlement summary; they are not converted into `UsageLimit`
capacity or pooled across accounts.

When `available_count` is greater than zero, Context Panel may make the separate
sibling GET request `/backend-api/wham/rate-limit-reset-credits` to look for
expiry evidence. The equivalent `/api/codex/usage` source uses the verified
`/api/codex/rate-limit-reset-credits` sibling. Only the required top-level
`available_count` and `credits` array are parsed. Each row must contain the
required `id`, `reset_type`, `status`, and valid `granted_at` fields; a row
contributes expiry evidence only when `reset_type` is `codex_rate_limits`,
`status` is `available`, and `expires_at` is a valid future date at observation
time. Missing, unknown, expired, malformed, capped, or otherwise ambiguous rows
reduce detail coverage without failing the normal usage refresh. A valid details
response supplies the newer count. If that read fails or violates the required
shape, the summary count from the usage response remains available as count-only
evidence and no detail timing is retained.

Persistence and companion sync are deliberately narrow: available count,
observation time, coverage (`countOnly`, `partial`, or `complete`), and known
expiry dates, including the earliest. Provider credit IDs, status/reset-type
strings, titles, descriptions, and raw rows are discarded. Companion payloads
attach the same optional sanitized summary to the matching account observation
without changing the strict schema version; older payloads decode as no
companion signal, and older readers ignore the additive field.

After a full account refresh failure, storage may retain only the prior count
with its original observation time. Detail coverage is reduced to `countOnly`
and expiry is cleared until a fresh read succeeds, so stale timing cannot be
presented as current guidance. A fresh explicit zero replaces prior
availability.

Advice on when to apply a banked reset follows the one rule under **Resets** in
[Use next ranking and launch receipts](#use-next-ranking-and-launch-receipts).
Stale, failed, inconsistent or count-only evidence gives no timing advice; the
account shows its last observed count and asks for a refresh.

The Mac app shows each account's positive observed count, earliest known expiry
or `expiry unknown`, observation freshness, and advisory reason. Medium and
large widgets mark banked resets on their account rows; the large widget adds
one callout for the banked reset that lapses first, which opens the reset
deadlines. The iPhone, iPad, and visionOS companion app reuses its large account
widget for current-only reset visibility. Watch, tvOS, and Top Shelf do not
include reset-credit copy. No surface opens an OpenAI action
surface.

Context Panel's reset-credit integration is permanently read-only. It performs
GET requests only and will not implement redemption, consumption, or any other
provider mutation route.

## Local Probe And Historical Every Code Evidence

The first OpenAI Limit Probe run confirmed the uncomfortable but useful shape of
the problem:

- ChatGPT visible text exposed plan/model language such as model names, `Pro`,
  `Instant`, and `Thinking`, but did not expose a percent/token counter or a
  reset time before exhaustion.
- Sanitized network response-shape scanning found account entitlement and plan
  fields, including subscription-plan style field names, but no obvious
  `used_percent`, token pressure, `reset_at`, weekly allowance, or five-hour
  allowance fields outside the Codex usage surface.
- The probe should remain useful as a diagnostic harness because it can detect
  if OpenAI later starts exposing cleaner fields, and it can produce redacted
  evidence across multiple accounts.

Codex-family tooling exposes a stronger path for Codex/Fast Mode. Upstream
Codex CLI has an app-server method, `account/rateLimits/read`, backed by a
backend client call that fetches live snapshots from the ChatGPT Codex backend:
`GET /backend-api/wham/usage` for ChatGPT-backed auth, or `/api/codex/usage` for
Codex API-style deployments. The payload maps into rate-limit snapshots with
provider window buckets, reset times, plan type, credits, reached-limit
classification, and additional buckets keyed by `limit_id`.

Historical Every Code investigation established that Codex percentage windows
come from authenticated backend responses rather than local token counts.
Context Panel now reads those live windows directly through Codex
credentials. Every Code and Codex Lab are retired: neither is a fallback, setup option, or active
auth/telemetry source. Historical snapshots remain readable.

## Codex setup

New installations offer Codex (`~/.codex/auth.json`, enabled), Claude, and
Antigravity; they no longer add a Codex Lab source. Existing Codex Lab entries
are retained as disabled historical records. An explicit `CODEX_HOME` is
respected when available to the process.
Signed apps launched by macOS do not inherit arbitrary terminal environment
variables; their saved account configuration and user-approved bookmarks are
what determine access. Codex sources use the existing live Codex limits connector.
A catalog monitors every readable ChatGPT account on each refresh.
`active_account_id` selects the CLI login, not Context Panel membership; changing,
clearing, or corrupting that selector does not hide readable sibling accounts.
An individual usage-service failure retains that account's previous limits as
stale without blocking healthy siblings. Removing an account from a readable
catalog or disabling its configured source removes it on a full refresh; stored
history remains. Malformed or empty catalogs report a setup error and never fall
back to unrelated top-level tokens. Unsupported API-key and unreadable rows are
skipped without discarding valid ChatGPT siblings. Multiple independently
configured client/auth sources remain supported
and the same ChatGPT account across sources is deduplicated. Context Panel does
not rotate client refresh tokens. When a usage read rejects a sign-in whose
access token has expired, the background refresh agent asks the Mac app to
read the latest Codex sign-in. It waits four seconds and retries that account
before publishing the reading. It starts the app in the background if closed.
A sign-in that still comes back expired shows **Signed out of Codex**.
A rejection before expiry or with unknown expiry asks the user to check the
sign-in. Both retain their last good measurements and original observation time.
Those saved measurements remain eligible for launch selection alongside healthy
accounts; missing or unknown capacity and limits exhausted before their reset
still cannot supply a launch.
After a scheduled reset passes, ranking can use an explicitly noted assumed
refill, as for quiet Google accounts; it never rewrites the saved measurement or
its observation time. If only saved readings remain, ordinary stale siblings
keep their existing recent-stale launch budget alongside the Codex exception.
The snapshot's `basedOnStaleReadings` flag identifies the ordinary stale-only
fallback; it does not assert that every candidate is a current measurement.
Ordinary network and service failures do not get this sign-in exception.
The next successful usage read clears the label and replaces the saved reading.
Context Panel adds no renewal-status feed and never excludes an account because
it infers that the renewal key expired. The program that owns renewal handles
renewal, terminal-failure alerts and launcher skips, under
[Q930](https://github.com/cbusillo/context-panel/issues/1028#issuecomment-6428257456).
[Codex credential recovery](codex-credential-recovery.md) records the
recommended recovery route and the options that were set aside.

Encrypted-only catalogs need a readable client auth file;
Context Panel does not bypass client credential encryption.

Existing Every Code and Codex Lab configurations are retained as disabled migration records,
with IDs, paths, imported credentials, bookmarks, and stored history preserved.
They are excluded from settings, provider polling, credential import, and cache
collection. When a retired client record exists, a missing Codex setup choice is
added disabled unless it was explicitly removed; existing modern client settings
remain unchanged. Account settings keep the saved configuration order.
Explicit client metadata takes precedence over path inference, so Codex
using a custom path or a historical configured ID remains supported.
The configuration stays schema 1. No automatic `CODE_HOME` or `.code/usage`
discovery remains; old payload decoding is retained for archived app data only.

### Local prompt-cache telemetry

Cache telemetry needs a separate folder permission from auth-file access:

| Client    | Folder                  | Recent cache measurement                                           |
| --------- | ----------------------- | ------------------------------------------------------------------ |
| Codex     | `~/.codex/sessions`     | Counter increments from a bounded sample of recent session records |

The picker accepts the matching folder before any usage records exist. If the
configured folder is a symbolic link, selecting that folder or its resolved
destination is supported. The bookmark stays keyed to the configured source;
selecting its parent, a child, or an unrelated same-named folder is rejected.
Codex session logs do not reliably identify the account that
produced each request,
so these stats explicitly say **Account unknown** instead of assigning historical
usage to the current login. The reader samples at most 64 files, 8 MiB total,
256 KiB per file, 64 KiB per line, and 2,048 observations; very large or old
session trees can undercount. Calendar folders are visited newest first within
366 days (plus tomorrow for timezone boundaries), with at most 8,192 directory
entries inspected. Sessions stored in older folders are outside this sample,
even if resumed recently. Copied event fingerprints are counted once.
These measurements are local cache samples, not complete provider billing totals.

Historical Codex Lab stored snapshots and history remain readable; temporary
Lab mirrors are pruned on the next refresh, with their normal age-based retention
still applying to observations already saved in snapshots.
Lab auth and telemetry sources are no longer collected, even when a saved record
has an explicit sessions path. Credentials, IDs, bookmarks and stored history
are preserved. To resume collection, connect a Codex home as a Codex account.

For Codex increments, the latest rate is a token-weighted 15-minute
bucket for the same source account and measurement window. Fewer than three
measured samples keep the comparison neutral. Incremental samples do not trigger
the legacy cache-break warning; an ordinary cold session is not enough evidence
of a caching regression.

The main app and refresh agent share the same mirror implementation. They read
only user-authorized source folders and persist normalized counter observations
into the canonical app-group `PromptCache` folder.
A per-source lock serializes mirror updates. Codex transcript text and auth data never enter these new mirrors. The widget
reads the app-owned mirror; it does not scan session logs. Unresolvable saved
bookmarks preserve last-good mirrors, whose observations still expire normally.
Turning off every OpenAI source clears its mirrored telemetry on refresh.
An app-scoped bookmark may not resolve inside the separately sandboxed refresh
agent; the signed runtime must verify that behavior instead of inferring it from
terminal access.

The widget's **Enable Cache** action and app's **Enable Cache Stats** action use
the same source-specific folder. After initial authorization, generate usage and
refresh to read the new session increments. Repeated refreshes must not count
the same events twice. Signed-app and signed-agent reads must both be verified.

### Codex Limits Connector

Preferred v1 connector scope:

- Fetch live Codex limits directly from the Codex backend usage endpoint shape:
  `GET https://chatgpt.com/backend-api/wham/usage` for ChatGPT-backed auth.
- Support provider window buckets, reset times, plan type, credits,
  reached-limit classification, and additional `limit_id` buckets.
- For ChatGPT-backed auth, filter model-specific additional buckets against
  `GET https://chatgpt.com/backend-api/models` so retired or unavailable models
  do not appear as usable limits. Treat that availability lookup as a display
  filter only: if it fails or returns no usable model identifiers, keep the
  usage endpoint's additional buckets rather than hiding possible active limits.
  The private catalog can expose a standalone GPT major/minor family while the
  usage endpoint reports a Codex-specific variant such as
  `GPT-5.3-Codex-Spark`. Match that narrow Codex variant to the standalone
  family, but do not use arbitrary substring matching or treat major-only and
  full sibling model names as family aliases.
- The existing Codex models request also checks whether Sol 6.2, Astra 6.2 or
  Astra 6.3 is getting a different agent prompt. An account's detail and its
  agent account notes show the same line when a listed model's opener or
  length differs from the December 12, 2026 catalog. Missing, unreadable or
  expired results read as unknown in the app. A normal refresh clears the
  line. Use next still follows account capacity and settings. Only the
  result and the names of changed models enter saved readings.
- Keep auth handling isolated and redacted; never log tokens, cookies,
  authorization headers, account IDs, emails, or raw response bodies.
- Expose a diagnostic probe that reports only sanitized structure, percentages,
  reset timing, bucket labels, and staleness.
- Mark this as an OpenAI Codex/Fast Mode percent-window source, not a general
  ChatGPT subscription counter.
- Do not require the Codex CLI binary or app server at runtime. The local
  `CodexRateLimitProbe` executable exists to prove the direct call path against
  an existing Codex `auth.json` while printing only redacted summaries.

### Google Antigravity Connector

Retired Gemini CLI OAuth, Context Panel-owned Google OAuth, Antigravity Keychain
reads, and private Cloud Code Assist requests have been removed. Google's FAQ
does not permit third-party software to use an Antigravity login for access to
Antigravity, so Context Panel must not copy, refresh, or call provider APIs with
AGY credentials.

The one source is AGY's `/usage` JSON, delivered after each run by its
[documented Stop hook](https://antigravity.google/docs/hooks/). Setup is guided:
Copy Setup copies one command to paste into Terminal. It uses only stock macOS
tools (`/bin/sh` and `/usr/bin/osascript -l JavaScript` with Foundation) to add or
replace only the named `context-panel-google-usage` entry in
`~/.gemini/config/hooks.json`, preserving other hooks. It creates a missing file
with mode 0600 and safely handles an empty JSON object. No `jq`, Python, or
developer tools are required, and it avoids `plutil -replace`'s failure on a
fresh `{}` seed. Malformed configuration is rejected without overwriting it.
Running the command twice produces the same configuration. Setup resolves AGY's
executable to an absolute path and targets the signed helper in the running
installed app bundle. The supported runtime is `/Applications/Context Panel.app`.
Existing sessions must restart to load it.
The command also sets `statusLine` in `~/.gemini/antigravity-cli/settings.json`
to the refresh agent's `--ingest-antigravity-account`, with `stack_with_default`
so AGY's own status line still shows. It does so only when there is no status
line or when the existing one is Context Panel's (this flag or the retired
`--ingest-antigravity-status-line`); a status line of your own stays. Without
Context Panel's status line, no new account readings arrive: if no account was
ever read, Google has no shared identity, so other Macs don't keep it; otherwise
it keeps the last account read.
Removal deletes only Context Panel's status line. Every other setting stays in
place.

The status line runs only in interactive AGY sessions. Its payload carries the
signed-in `email`; the helper reads only that field, prints nothing, and keeps
the lowercased email in the app-owned Keychain, rewritten at most hourly or
when the account changes. The connector shares Google under that account's
keyed identity until AGY reports another account
([shared account identity](shared-account-identity.md)).
Context Panel never edits AGY configuration itself.

1. AGY's Stop hook runs `agy -p "/usage" --output-format json` with a bounded
   timeout and pipes stdout to the refresh agent's `--ingest-antigravity-usage`.
2. The helper bounds input to 64 KiB and requires a successful `usage` command.
   It directly decodes `command.data.groups[].buckets[]`: bucket ID, optional
   remaining fraction, reset time and disabled state. It neither translates to
   the retired status-line schema nor accepts that schema.
3. Valid observations atomically replace the privacy-filtered App Group bridge.
   The existing private snapshot filename is retained for saved-data continuity.
4. The helper immediately merges local Google readings into the normalized store
   using the existing refresh lock and a bounded wait. The connector reads the
   saved bridge inside that lock, so a waiting publisher consumes the latest
   saved reading instead of retaining an earlier in-memory observation. Other
   accounts retain their readings; other providers are not refreshed. Widgets and the app are
   notified through the normal snapshot-change path. The normal companion
   publisher and warning delivery run after the local save; remote delivery
   remains best effort within the hook timeout and depends on CloudKit availability.
5. The normal Google connector also reads that same sanitized snapshot. It
   never accesses AGY credentials. When the status line has reported an
   account, the connector derives Google's keyed shared identity from it,
   as the other providers do.

On October 26, 2026, AGY 1.4.7 was tested with a temporary project's
`.agents/hooks.json`, explicitly mounted with `--add-dir`. A successful headless
prompt fired Stop once; `/usage` launched inside it returned structured JSON
without re-triggering the hook. The temporary hook and project were removed.
This proves project-hook compatibility on that version. The documented global
hook location remains for the post-release check; global hooks were never
changed by this experiment. The installed-app proof requires the user to apply
setup after a release carries the new reader and confirm its actual hook and
command advance the local Google observation. Stop waits for the bounded
`/usage` export and local publication before the AGY turn finishes; this adds
export latency but consumes no model turn.
AGY 1.4.7 no longer invokes custom status lines in headless mode, so the old
status-line parser and setup path have been removed.

Unknown input fields are deliberately discarded. In the quota bridge, email,
account identifiers, conversation/session IDs, paths, transcript metadata,
prompts, raw input, tokens, and decoder details must never be persisted or
logged. The status line's email is the one exception: it is kept only in the
app-owned Keychain, never in the bridge, snapshots, CloudKit or logs. The bridge file
lives outside the normalized provider snapshot store in a `0700` directory as a
`0600` regular file, with bounded reads, anti-symlink checks, and atomic
replacement so malformed input cannot destroy the last good observation.
Before each new bridge write, best-effort cleanup considers only the writer's
exact canonical temporary-file names once they are at least 24 hours old. It
uses the already-open directory descriptor and removes only bounded `0600`
regular files owned by the effective user with one link; unsafe entries and all
cleanup failures are ignored so ingestion and the last good snapshot remain
independent of housekeeping.

Quota observations are event-driven while AGY CLI runs, not independently
pollable background data, including non-interactive AGY agent runs.
Missing bridge data is setup-required, and empty or unrecognized data is
unknown. Idle time alone does not make an observation stale because normal AGY
usage invokes the callback. When an explicit reset deadline passes without a
new observation, Context Panel preserves the last observed pressure internally
and presents the elapsed bucket as `≈100%` remaining and `≈0%` used. The
approximation marker means the scheduled reset is assumed rather than observed;
the next AGY run replaces it. This presentation inference must not be written
into observed history or used as high-confidence forecast evidence, and it must
not create stale or refresh-needed UI by itself. Use next still ranks it as a
fresh window (see [Use next ranking](#use-next-ranking-and-launch-receipts)), so
a quiet account stays launchable and its next launch brings a real reading.
Context Panel makes one immediate reset-expiry retry, then keeps unchanged AGY
observations on the configured low-frequency background refresh cadence. Saves
that only update prompt-cache telemetry, and refreshes that contact no provider
account, do not consume the provider retry attempts.
Every reported active bucket remains distinct. Context Panel may humanize the
bucket ID and recognize literal `weekly` or `5h` tokens already present in that
provider identifier, but it must not infer a window from reset timing or add
per-model buckets together as account capacity. Disabled buckets remain
sanitized source evidence but do not appear as active capacity.

Copy Remove copies a matching Terminal command that removes only
`context-panel-google-usage` from its hooks file, without requiring AGY on PATH.
It is safe to run twice or when the file is absent.
Restart existing sessions after removal. Context Panel's separate
Forget action deletes only its sanitized snapshot. No login file is read,
changed or copied by the integration.

### Grok Weekly Pool Connector

In Mac Settings, add a Grok account, enter a Grok Build key with CLI and SDK sign-in
permission, and select the expiry date shown for the key. Context Panel stores
the key and its expiry in Keychain so the app and the background refresh agent
can use it. Use **Replace the Grok key** on the account to update both. Removing
the account deletes its key from Context Panel’s Keychain store.

The connector exchanges the key at `api2.cursor.sh/auth/exchange_user_api_key`
and reads the shared chat and Build weekly pool from `GetSandUsageStatus`.
The app and widget use the weekly usage percentage, reset and availability.
Extra Usage Credits show the reported prepaid balance separately.
The usage endpoint is unofficial. Refresh failures preserve the last usage
reading with a saved status. A rejected exchange asks for a replacement key.
The account starts showing the key’s expiry date two weeks in advance.

A live exchange on December 17, 2026 issued access and refresh tokens with the
same expiration about one hour after issuance. The key's own expiry is months
later. The connector keeps only the key and exchanges it when reading usage.
See [the live evidence](https://github.com/cbusillo/context-panel/issues/1279#issuecomment-7827153052).

### Claude Subscription Connector

Claude subscription pressure should use a Context Panel-owned Claude OAuth
credential when the user explicitly connects Claude in Settings. The refresh
agent calls `GET https://api.anthropic.com/api/oauth/usage` and stores only
normalized percent windows such as `five_hour`, `seven_day`,
`seven_day_opus`, `seven_day_sonnet`, and `seven_day_oauth_apps`. Current
structured `limits[]` entries are preferred by canonical ID, while legacy
top-level utilization/reset windows fill only missing IDs. Tokens are stored in
Context Panel's own Keychain item;
Context Panel must not read Claude Code's Keychain item or Claude Desktop
cookies/storage.

Quota pressure and effective execution access are separate. A 100% plan window
remains limited even when paid usage credits allow the next request. Context
Panel derives one account-level access state from account-wide five-hour and
weekly windows plus `spend.enabled`, falling back to
`extra_usage.is_enabled` only when the structured spend signal is unavailable.
The normalized state can be available, under pressure, blocked until reset,
using paid fallback, unknown, or degraded. Only that enum and an optional reset
time are persisted and synced; spend amounts, balances, organization data,
disabled reasons, and raw response fields are discarded.

Claude Code's supported status-line JSON was useful research evidence but is no
longer a fallback or runtime diagnostic source for Context Panel. Claude Code's
status-line input can contain `rate_limits.five_hour.used_percentage`,
`rate_limits.five_hour.resets_at`, `rate_limits.seven_day.used_percentage`, and
`rate_limits.seven_day.resets_at` for Claude.ai Pro and Max subscribers after a
Claude Code session receives an API response, but Context Panel must not read or
cache those files.

That status-line surface is interactive-session scoped. On
2026-05-06, a local non-interactive probe using `claude -p "Reply with exactly
OK." --output-format json --verbose` emitted a `rate_limit_event` with
`rate_limit_info.status`, `rateLimitType`, and `resetsAt`, but did not emit
`used_percentage` and did not refresh the configured status-line cache. A local
`claude -p "/usage" --output-format json --verbose` probe returned only that the
Claude Code subscription was in use, not the five-hour or weekly usage
percentages. This means an external `claude -p` agent path
does not by itself provide official subscription percent pressure.

Local binary/bundle inspection found runtime strings for
`anthropic-ratelimit-unified-*`, `utilization`, `five_hour`, and `seven_day` in
Claude Code/Desktop surfaces. It also found the Claude web/desktop usage hook:
the installed Claude app calls
`GET /api/organizations/{active_organization_uuid}/usage` and refreshes it on a
five-minute interval from the settings usage page. The usage page component is
what renders "Claude subscription usage", current-session/five-hour usage, and
weekly limit rows.

That endpoint was the strongest direct subscription API candidate found, but it
is authenticated through the Claude web/app session. A local automated browser
probe against `https://claude.ai/settings/usage` on 2026-05-06 was blocked by
Cloudflare before login/session reuse, so Context Panel must not treat embedded
WebKit scraping or Claude Desktop session replay as a background refresh source.
The old manual Claude web capture flow has been removed in favor of explicit
OAuth setup.

On 2026-05-14, `claude setup-token` was verified as insufficient for usage
refresh because its token is inference-only and `/api/oauth/usage` rejects it
for missing `user:profile`. A full-scope Claude Code OAuth credential with
`user:profile` and `user:inference` returned HTTP 200 from
`/api/oauth/usage`, including five-hour and weekly utilization/reset windows.
This was proof only; shipping code should use Context Panel's own
user-consented OAuth credential rather than reading Claude Code credentials.

No safe persisted local Claude Desktop file/cache containing official
subscription percentages was found.

The official Claude Code authentication docs say macOS credentials are stored in
the encrypted macOS Keychain. Context Panel must not read Claude Code Keychain
secrets or try to extract existing subscription OAuth tokens.

Preferred v1 connector scope:

- Let the user connect Claude from Settings using the visible Claude OAuth code
  flow. Store only the resulting Context Panel-owned OAuth tokens in Keychain.
- Treat this credential as separate from Claude Code or Claude Desktop login.
  If its refresh token is rejected, show `Reconnect required` even while the
  Keychain item remains present; credential presence alone must not render a
  green connected state.
- Only an authorization rejection or an explicit invalid, expired, or revoked
  refresh-token response should trigger that state. Keep malformed requests and
  transient token-endpoint failures as redacted diagnostics instead of telling
  the user to reconnect.
- Refresh `/api/oauth/usage` in the app and background agent. Treat
  `current_value` or legacy `utilization` as percent used and persist only
  normalized limit windows plus the privacy-safe account access state.
- A saturated account-wide window with paid fallback enabled remains a limited
  quota but reports paid fallback active. With fallback explicitly disabled it
  reports blocked until the latest known blocking reset. Missing or malformed
  fallback evidence is degraded rather than assumed available or blocked.
- Model-scoped saturation does not by itself claim an account-wide block.
- Send Anthropic's current OAuth beta header on refresh-token grants. The
  official Anthropic SDK requires `anthropic-beta: oauth-2025-04-20`; omitting
  it can reject an otherwise valid Context Panel refresh token.
- Do not read Claude Code status-line caches, stats caches, `ccusage` output,
  raw transcript JSONL files, prompts, account UUIDs, emails, organization IDs,
  token blobs, or Claude Code Keychain items as provider usage sources.
- If the OAuth usage endpoint omits a limit or reset value, preserve that
  unknown state instead of filling it from a local Claude Code cache.

## Product Decisions

### Anthropic account and banked-reset findings (2026-10-01)

Each Claude account uses its own Context Panel OAuth connection. Choosing Claude
in **Add account** and signing in creates an independent Keychain identity;
connect each entry separately. Signing into Claude Code or Desktop does not
connect that entry. The signed publisher's normalized snapshot was observed to
contain one healthy Claude account with session and weekly utilization/natural
reset times; its configuration had no second Claude entry. This does not verify
a second account, and a candidate build has not yet passed signed native
acceptance.

Anthropic's [limit reset documentation](https://support.claude.com/en/articles/17007452-what-is-a-limit-reset)
places banked reset offers and their expiry in web/Desktop **Settings → Usage**.
These offers are separate from the weekly natural reset schedule and usage
credit balances. Read-only inspection of Claude Desktop 2.16120.0 program assets
found a settings usage GET with `cedar_ember=1&skip_spend=1` and a `cedar_ember`
grant inventory. Current Claude Code 2.1.286 program strings also contain the OAuth
cedar_ember/skip_spend read route and the `claude-cli/` compatibility User-Agent
format. The optional adapter uses that observed format; ordinary usage headers
remain unchanged. This header alignment is a source lead, not proof of either
private account’s offers. After ordinary OAuth usage succeeds, the connector now makes
one optional GET to the same OAuth usage endpoint with those flags, using only
that account's Context Panel-owned access token. It does not retry, rotate tokens
or log raw responses for the optional request. That request has a three-second
timeout. Failed, unsupported or malformed inventory reads have a six-hour
process-local cooldown per account/endpoint, shared across newly constructed
connectors; ordinary utilization continues on every refresh. Restarting the
publisher permits one new probe. A successful read repeats on the next ordinary
refresh; watch installed acceptance for vendor throttling before adding a
success cache interval. OAuth support for this inventory
has not yet been verified by a signed canonical runtime; the web/Desktop source
is static schema evidence, not authenticated proof for either account.

A valid eligible inventory supplies remaining resets, deduplicated by transient
grant ID, and each grant's `ends_at`. Only positive `resets_left` that explicitly
clear `seven_day` count. Paused/expired grants, zero-left offers and model-only or
unrecognized grants do not add general weekly capacity. The excluded offer and
unrecognized counts appear separately. Malformed or absent inventory and rejected optional requests leave
the known usage windows intact. IDs and provider metadata are discarded; only
count, observation, coverage and dates enter the shared sanitized snapshot.
The consuming reset POST is never used. When no prior summary exists, absence of an inventory is **Banked resets unknown**,
including on a connected Claude account. It is not a zero balance. If an optional
read is missing or fails after an inventory was observed, keep its original dates
and observation time as **Last observed**. Known expired entries stop counting
even across repeated failures; undated historical counts remain explicitly stale
and cannot support current widget advice. Do not infer an offer expiry from `seven_day.resets_at`, a spend
balance, an issue comment or a sibling account. The owner declined manual fallback
on #719 pending investigation of the automatic source used by Claude web/Desktop
and additional OAuth usage fields. No manual balances or speculative API fields
were added. Existing reported reset summaries retain their observation time, coverage
and known dates.

### Current Codex homes and OpenAI recovery

In **Settings → Accounts**, each entry has an enable switch and **Remove account**.
Removal changes only panel configuration membership, under the shared refresh
lock; it does not delete Keychain credentials, bookmarks, CLI logins or home
folders. A busy refresh asks the user to retry. Removed entries stay removed after
reloading, and the next full refresh drops their live lanes while history remains.
Local removal markers prevent the retired-source setup migration from recreating
an explicitly removed default entry. Account controls pause while removal commits
so a queued name/toggle edit cannot restore the old whole list. Re-adding an
OpenAI or Claude entry requires selecting its source or signing in again; retained
credentials are not automatically attached to the new entry.
Use **Add account**, choose the provider, then pick a Codex sign-in (OpenAI),
sign in (Claude), or add Antigravity and use **Copy Setup** to set up a
replacement. Antigravity has one configured bridge source at a time.

An imported login can continue supplying current API quotas after its original
auth file disappears. Settings explicitly marks an unavailable configured source
and distinguishes use of a saved login from a readable source. Rebinding is
required to receive subsequent changes to that home; valid cached quota data is
not evidence that the missing folder is readable.

In Mac Settings, **Select Codex Home** binds an account to a user-selected home
containing `auth.json`. Select the main `.codex` home or an account-specific home
inside `.codex-accounts`, then repeat for each additional OpenAI entry. Local
nicknames remain independent of folder names. Paths remain configurable.
The picker saves the existing read-only security-scoped bookmark for the auth
file while the selected folder is accessible. It changes no entitlements.
Rebinding clears that entry's imported credential so a previously cached login
cannot override the newly selected source. The normal app/refresh-agent adapter
serializes with this change through the existing refresh lock; if refresh owns
the lock, retry Connect Home when it finishes. Bookmark readability is checked
before the binding is saved. The adapter
then reads quota and automatic banked resets through the existing API routes.
Credentials are never displayed or logged, and CLI homes/logins are unchanged.

New default configuration no longer adds a Codex Lab source. Historical entries
remain stored but are excluded from active Settings and collection. Connect a
Codex home through a Codex entry to resume collection.
Shared session history is not an account-attributed quota source; the three
current homes were observed to resolve to one shared sessions directory.
The sessions-only route remains available for genuinely separate histories,
with explicit guidance to select a home for automatic banked-reset data.

### Agent-readable account snapshot

The installed Mac app provides a headless snapshot reader at its stable executable
path. It updates with the app; no separately compiled reader is required:

```sh
"/Applications/Context Panel.app/Contents/MacOS/Context Panel" --account-snapshot
```

For a launcher that accepts a command array, configure the executable path as the
first element and `--account-snapshot` as the second. Invoke the executable
directly so stdout and the exit status reach the caller; `open -a` does not relay
them. Existing launchers using a separately built reader continue to work until
their private command configuration is changed after installing an app with this
mode. The command exits before SwiftUI, the app delegate, provider services, or
refresh-agent registration are initialized, including when the app is already
open. It uses the app's existing signing, sandbox and App Group access; no new
entitlements or provisioning profiles are required.

`swift run ContextPanelAccountSnapshot` remains available for source development
and uses the same command implementation. Both emit a versioned JSON projection
of the canonical App Group `Context Panel` store. `--storage-root <directory>`
selects an explicit store containing `accounts.json` and
`Snapshots/current-snapshot.json`; it is useful for fixtures or another private
operator-selected root. The command reads saved normalized history for burn
estimates. The directory must be readable in the caller's execution context;
the installed app remains sandboxed and cannot bypass macOS access restrictions.
Use `--account-snapshot --help` on the app for reader usage. Invalid arguments
exit with status 64, and unavailable or unsupported storage exits with status 1;
only a successful read writes snapshot JSON to stdout.
The publisher must have saved `accounts.json` (for example after an account
setting is edited). An unsaved default configuration deliberately fails closed;
the reader does not invent default accounts or persist them.

#### Refresh before reading

To collect and save readings before taking a snapshot, invoke the installed app
directly and wait for it to exit:

```sh
"/Applications/Context Panel.app/Contents/MacOS/Context Panel" --refresh-now
"/Applications/Context Panel.app/Contents/MacOS/Context Panel" --account-snapshot
```

Check the first command's exit status before using the snapshot for an account
choice. `--refresh-now` forces a refresh of every enabled, non-retired local
source through the app's existing provider adapters, even if the saved snapshot
is fresh or Background Refresh is off. It exits after the canonical local
snapshot and history have been saved. It runs headlessly, including when the
app is already open, and does not register or repair the background helper.
It uses the installed app's existing credential, bookmark, sandbox and App
Group access. It does not add accounts, change CLI logins, launch AGY,
deliver alerts, or change background settings. As with an ordinary refresh, it
applies existing setup migrations and shared account removals.
It uses the same account identity
resolution and companion synchronization as an ordinary app refresh. Exit status
describes provider collection and local persistence; companion availability is
reported separately in the app's diagnostics.
The command waits for that normal synchronization too; slow iCloud responses
can delay exit even after the local save completes.

If another refresh holds the lock, the command retries for up to 30 seconds
before reporting contention. It still performs its own forced refresh once it
acquires the lock.

OpenAI sources bound to session folders import local observations rather than
polling a provider. Their success output includes the observation time too;
run the configured CLI to produce a newer session observation when needed.

Exit status **0** means every enabled source returned usable readings and the
local save completed. **1** means setup is unavailable, no sources are enabled,
another refresh still owns the lock after that wait (retry after it finishes),
a source returned no usable reading, or collection/storage failed. Successful sources are still
saved when another fails. Stdout reports completed sources; stderr gives the
failure reason, identifying setup rows by provider and their position among all
remaining enabled sources rather than
account names or IDs. **64** means invalid arguments. Use `--refresh-now --help`
for usage; this mode accepts no storage-root override. Use `--account-snapshot`
afterward for the versioned JSON contract.

**Google is an import, not a poll.** The command includes the Google adapter,
which reads the latest sanitized [AGY bridge export](#google-antigravity-connector).
On success it prints that export's original observation time. An older export
can still be a valid event-driven reading; success does not mean AGY observed
quota during this command. Run the already-configured AGY CLI to publish a new
observation, then refresh and read again if a caller needs newer Google data.
Missing, malformed or unusable bridge data makes the command fail explicitly.
Context Panel does not use AGY credentials or private quota endpoints.

The helper's internal `--refresh-once` flag uses the same Google adapter, so it
can import an unchanged export while other sources obtain newer readings.
OpenAI sources bound to session folders also import local observations.
The flag also exits zero after caught refresh errors and does not establish
success for each source. It is not the supported command; use `--refresh-now`.

Schema 1 has `schemaVersion`, `readAt`, `savedAt`, `accounts`, `answers`,
`deadlines`, `providers`, `headline`, `ranking`, `resetPrompts`,
`configurationErrors` and `providerRefills`. `answers.tightestAccountID` repeats
`closestAccountID` under the word the UI uses. Each row has an opaque local ID,
provider, local label (typed, including email-like names, or an unnamed Claude
account's profile login), shared panel `state`,
observation time, windows, and a stable opaque `configurationID` for the
configured source. The row `id` identifies its current logical lane and can
change when a connection first establishes the account or a catalog source gains
or loses members. Track the source using `configurationID`; multiple catalog
members can share that value. Rows also include reported usage credits and a
separate `bankedResets` object. Account states are `available`, `closeToLimit`,
`limited`, `unknown`, `stale`, `refreshing`, `unavailable`, `notConnected` and
`off`. Every configured non-retired account is included; the reader does not
invent unconfigured accounts. Membership and states use the shared
`AccountOverview` projection over `AccountCapacity` membership, and burn uses
`AccountBurnRateEstimator`, matching the account overview.

Windows include their own observation time, unit, used/limit quantities,
nullable `remainingFraction` and `period` (from
[`MainLimitWindow`](../Sources/ContextPanelCore/MainLimitSummary.swift);
null when the period is unknown),
`naturalResetAt` and nullable `burn` (units per hour, observation duration,
sample count). Burn is null when there is insufficient history or the account
is not current. A burn `sampleCount` of zero means a whole-window average rather
than measured recent pace, matching the panel's window-average label. Windows
retain `confidence` and `presentationAssumption` so event-driven scheduled-reset
estimates match the panel without being mistaken for new provider observations.
Optional fields inside provider summaries may be absent; absence means unknown.
Aged polling observations and future observations do not supply live capacity.
Event-driven AGY idle age alone does not make a reading stale. Event-driven scheduled
resets remain explicitly estimated. Banked-reset state is independent of usage-window freshness:
the summary contains provider-reported count, coverage, observation time and
known expiries. Missing banked data has a null summary and unknown state;
`unknownExpiryCount` states how many dates are missing, including for older
publishers whose complete coverage stored only the earliest expiry.
Known expired offers disappear from the current count and deadline list at the
expiry instant. Historical observations remain in the stored provider report.
Saved/failing reads keep unexpired offers explicitly marked last seen. A reported
zero remains distinguishable from no observation.

Each account also exposes `showInWidgets`, `agentUse` (`normal`, `last` or
`never`; Use next never picks a `never` account), `useLast` (true when
`agentUse` is `last`, kept for schema-1 readers), its nullable tightest
`remainingFraction`, `limitingWindowID`, and `limitingWindowLabel`. The headline
fraction measures that limiting window, which can change between readings; it
is not a weekly allowance or a burn-rate sample. Read the `windows` entries
with `period: fiveHour` and `period: weekly` for their separate remaining
fractions and resets. Retain each matching entry when model-specific windows
share a period. Each window's `isCurrent` reports its own freshness, independently
of a sibling window. A saved window keeps its measurement and observation time,
but exports no live `burn`; an absent `isCurrent` in an older snapshot is unknown.
Read that flag together with the account's state: a current measurement does not
make a paused or unavailable account usable.
For weekly pacing and banked-reset burn summaries, read the
weekly window's own `burn`, not changes in the headline. `burn` is the
conservative pace: the higher of the last day's and the last six hours'
estimates, which the panel's warnings and Use next read. Each window also has an
additive schema 1 `recentBurn` with the same fields (`unitsPerHour`,
`observedDurationHours`, `sampleCount`) over only the last two hours, so a check
every 30 minutes sees an account that stopped or sped up (#1085). It needs the
same 30 minutes of observation and two usable intervals as `burn`, which
5-minute readings meet within two hours; it is null with fewer recent readings,
and like `burn` it is never a whole-window average. The headline label is null
without a limiting window. These are additive schema 1 fields; older readers
retain all existing fields, and consumers of older snapshots treat missing
fields as unknown.
Each `providers` entry has an additive schema 1 `unusedCapacity` object (#1080).
The refresh pass computes it from saved history since the start of last calendar
week in this Mac's calendar, at most every 30 minutes, and keeps it in
`current-snapshot.json` (history files omit it), so this reader never scans
history for it. `lastWeek` and `thisWeek` each give `start`, `end`,
`quotaPointsLeftAtReset` and `resetRefills` (the weekly percent each account
still had when its week refilled at its normal reset, summed across accounts:
the burn to act on), `quotaPointsLeftAtSurpriseRefill` and `surpriseRefills`
(what accounts had left when a provider-wide refill landed early: context, not a
missed reset; a banked reset applied early counts in neither),
`bankedResetsExpiredUnused` (banked resets whose count dropped at their expiry,
not by being applied), `usageCreditsExpiredUnused` and `readings` (zero means no
saved readings, so the week is unknown, not clean). Usage credits count as expired
only at a known expiry: the provider's own date, or else the day Chris entered in
Settings (OpenAI reports none; see below). The balance an account still held at
that expiry counts as expired unused; without a known expiry the field is
absent. `lastWeekLine` and `thisWeekLine` are the sentences the app's provider
view shows, for example "Last week: OpenAI let 60 points refill unused at its
normal reset; a surprise refill came with 385 points still left."
`unusedCapacity` is absent until the refresh pass has run in the current week.
Each `providers` entry also has an additive schema 1 `unusedAtPace` object: what
will refill unused at the current pace, worded from the provider's pace forecast
(the same one the reset rule uses), from the current reading with no extra
history read. It has `runsOutBeforeRefill` (every point is used before it
refills), `refillsUnusedPoints` (percent points of one account's weekly window,
summed over the provider's accounts, that refill unused at the measured pace),
`pacePerHour`, `paceMeasured` (false means no account's pace is measured and the
points assume nothing more runs), `usageCreditsLeft` (the current balance across
the provider's accounts, null when none reports one),
`accountsSpendingUsageCredits` (accounts with a positive balance and reported paid fallback or exhausted weekly quota), `usageCreditsExpireAt` and
`usageCreditsExpirySource` (`provider` when a balance reports its own expiry,
which wins, else `entered` for the day Chris entered under Settings > Usage
credits; both null when no future expiry is known), and the sentences `line`
and `usageCreditsLine`. Credit balances remain local. The display reports
whether credits are currently being spent and directs the Supervisor to Use next's
target; it does not invent an amount that will expire unused from one balance.
When nothing is at risk, `line` says so. `unusedAtPace` is
absent when the provider has no current weekly reading to forecast from.
`answers.closestAccountID` is null
without reliable current capacity. `answers.useNext` contains at most one
recommendation per provider, with the selected opaque `accountID` from that
provider's [ranking](#use-next-ranking-and-launch-receipts) and a one-line
`reason` for display. Older snapshots can omit `reason`. `answers.useNextCyber`
is the same choice limited to accounts whose `cyberAccess` is true, for each
provider where any account has it. `cyberAccess` is true when the provider lists
a cyber program for that login: an OpenAI Codex model offering a program beyond
`standard`, such as Daybreak, or an Anthropic `claude-mythos` model. It is false
when the list has none, and null until a read succeeds; a failed read keeps the
last answer. `answers.providersByRoom` is advice for whoever decides what to run: each
provider's `state` (`spare`, `onPace`, `short` or `unknown`), the quota points
that refill unused at the measured pace, when that room is lost
(`roomExpiresAt`), when a short provider runs dry (`runsOutAt`), its next refill,
the soonest banked reset (only the Director applies one, so it never counts as
room) and the provider's `line`. Unused refill counts as spare only from a
quarter of the remaining quota, so a provider on pace never reads as scarce.
`answers.quotaNote` joins those lines under one guard line (the task still picks
the model; never invent work to spend quota), with the spare-quota guidance when
any provider has room. Callers show `full` when `signature` changed since they
last showed it, and the self-contained `brief` otherwise; the signature moves
only when a provider's state changes or a banked reset appears or expires. The
wording was tested with OpenAI, Anthropic and Google models (#1200). `deadlines` is a
sorted list of known future expiry dates, safe local IDs, typed account labels,
observation times and states. Unknown expiry dates are never invented. App,
widgets and companions consume the same account math; widgets alone filter Show
in widgets.
Hiding an active account does not pause collection or limit warnings. Previously
paused accounts retain their pause and have an explicit Resume updates action.

The companion payload adds optional display metadata containing opaque IDs,
typed labels and display/availability flags. Older payloads remain decodable.
No new CloudKit record type, server schema or entitlement is introduced.

No credentials, source paths, raw provider responses, diagnostics, credential-derived
account identity or transcript/cache payloads are exported. Explicitly typed local
names and aliases retain email addresses under the Owner decision on #719, as does
an unnamed Claude account's profile login under #760;
secret/path patterns in those labels and provider-derived window labels remain redacted. IDs are local opaque projections,
not provider identifiers. The command does not access Keychain, auth files,
bookmarks, session files or provider endpoints; it performs no writes, migration
or refresh. It exits nonzero with a bounded diagnostic if the required files
cannot be decoded or have unsupported schemas. Missing history means unknown
burn, not a fabricated zero pace. JSON success proves only a saved-data read;
consumers must check state and timestamps. The catalog skill can consume this
contract without provider credentials. Never publish private live exports in
issues or PRs.

- Treat `unknown`, `manual`, `observed`, and `official` as distinct confidence
  levels in the data model and UI.
- Never overload quota pressure to answer whether the next provider request can
  run. Present effective provider access independently on the app, full widgets,
  Watch app, and tvOS surfaces. Space-constrained Watch complications keep their
  selected capacity presentation whenever any selected lane has a usable value,
  and use the access alert as primary content only when every selected lane is
  indeterminate. This prevents one provider's access state from replacing
  current capacity for another provider.
- Do not block the whole widget when one provider cannot expose usage. Show stale
  or estimated state for that account and keep official data for other accounts.
- Prioritize OpenAI ChatGPT forecasting in the UX even if the first automated
  data source is manual/local, because it directly answers the fast-mode problem.
- Keep provider terms and account safety ahead of automation convenience.

### Use next ranking and launch receipts

Use next is the one account strategy. Launching agents follow its account and
report its target pace; they choose models themselves. App, widgets, companions
and the agent snapshot use `AccountOverview.useNextRanking`.

- Spend whatever expires first: each account's general weekly quota before its
  own reset, banked resets before their expiry, and usage credits before theirs.
  Deadlines within an hour of the earliest in their group count as equal; equal
  deadlines prefer the larger spendable allowance, then the saved account order.
  An unstarted OpenAI clock and an assumed refill have a full window from now.
  There is no starter rule, weighted split, use-last tier or heavy-week mode.
- Use last keeps enough for you to reach its reset at your pace so far this
  week, and at least 3%. Agents use only what's left over before it expires,
  or all of it once your other accounts are out. The cushion uses the faster of
  the window-to-date average and the recent measured rate, counting all activity.
  With no usable pace reading, it holds the balance. Launch receipts affect
  launch spreading only.
  Release it only when no other enabled, connected account may still have quota,
  including one waiting on its short-window gate. The name remains "Use last".
  Unreadable other-account quota holds the cushion and asks for refresh/sign-in.
  Two marks on one provider remain a configuration error; the cushion is ignored.
- A banked reset is conditional capacity. Claude counts only positive resets
  that explicitly refill `seven_day`; zero-left offers and model-only or unknown
  grants appear separately and cannot steer launches. Old Claude inventories
  without this qualification need a fresh reading. If a reset expires before
  the natural refill, the account gets a zero-percent target before that expiry.
  Multiple resets sharing an expiry include the work needed between applications.
  The requested depletion time leaves a day for the Director to apply the reset;
  after that lead passes, the target uses the actual expiry. When a target cannot
  be met, the panel does not promise a depletion time. In the final 24 hours,
  the panel and agent report give the expiry deadline. Agents keep following
  Use next, including its cushion for personal use. An empty account can use
  a worthwhile reset as soon as the provider needs it or the account has
  reached its depletion target for an expiring reset.
  In the final hour it can also recommend a worthwhile partial reset while
  other quota remains. Eligibility, reset value and earlier-expiring credits
  still govern that recommendation. Only the Director applies a reset.
- Credits require exhausting an account's plan quota first. A known credit
  expiry can bring that account forward, including the quota that must be used
  to reach credits. Otherwise credits follow plan quota, including the marked
  account's last quota. The provider's expiry wins over the date in Settings.
  Credits that expire before a banked reset are spent before recommending that
  reset. Credit burn comes from intervals at zero quota or on paid fallback over
  the last day, restarting the
  estimate after a top-up. Credit runway in weekly points uses that account's
  measured weekly burn as an estimate. Without both measurements, the credit
  runway stays unknown and the outage warning uses known capacity. Companions
  receive only availability, expiry, observation time and measured hours of runway,
  never the raw credit balance or credit-denominated burn rate.
  If weekly burn is zero during credit spending, `creditWorkloadMultiplier`
  expresses measured runway divided by hours to its deadline: twelve hours of
  runway expiring in six hours requires twice the recent credit workload.
  The weekly percentage target stays unknown when that conversion is unavailable.
- `forecast` reports measured provider pace, capacity until the next natural
  refill, sustainable points per hour, and whether that capacity requires the
  Director to apply a reset. Measured demand above capacity is capped so work
  can last until that refill. An earlier expiry raises the current account's
  target to use the expiring capacity, after which the next reading replans the
  remaining work. `minimumExpiryPace` includes intervening plan refills when an
  expiry is beyond the next refill; `expiryNeedsMoreWork` and `refillsUnused`
  say when measured demand is too low and real work needs to be added.
  Percentage points form an index across accounts,
  rather than a claim that different paid plans have the same size.
  The provider target is allocated across accounts in expiry order, capped by
  each account's short-window capacity. Later accounts can therefore have
  positive targets for parallel work. Their sum is the published provider target.
- The general weekly window drives the order, not a model-only window such as
  gpt-reserve. Accounts with no known quota or reset time cannot take launches.
  The 5-hour gate holds an account below five points left, or when its burn would
  exhaust that window before it resets. OpenAI's paid fallback can still work
  beyond a used-up gate. All exclusions say why and when capacity returns, if known.
  Paused weekly quota stays in the forecast but does not become another
  account's current target. A paid fallback route spends credits until its gate
  opens; that account's weekly quota is reconsidered at the next reading.
- Batches follow the same deadline order. Pending receipts count as estimated
  spend using measured points per launch, until two distinct later observations of that account’s general quota or
  thirty minutes acknowledge them. Older companion save timestamps cannot acknowledge a receipt. Without a per-launch estimate
  each pending launch counts as filling its account. Ordinary accounts, including
  a Use last account whose cushion has released, remain available when all pending
  launches are still awaiting a reading (#1213). While a cushion is held, picks
  stop once projected spend reaches the cushion. No command or credential path
  travels with this count-only evidence.
  The order projects successive picks after pending spend; refresh after a
  batch for the new targets. A later projected pick can have a zero current target.
- Saved-only readings publish their age and never claim Use next. Their launch
  order is available while the oldest ranked reading is less than thirty minutes old. Codex's expired-sign-in fallback keeps
  its existing explicit saved-reading and assumed-reset notes.

Each ranking entry has `accountID`, `label`, a detailed `reason`, `deadline`, `unstarted`,
`remaining`, `burn`, `burnEstimated`, `reserve`, `pendingLaunches`, `notes`,
`targetPointsPerHour` (allocated work; unknown on saved-only readings or unconverted credit work),
`depleteBy` (only the selected account, null while holding a cushion or when the target cannot be met), `availablePoints`, `pointsPerLaunch`, `bankedResetExpiresAt`
`spendsCreditsBeforeReset`, `creditWorkloadMultiplier` and the qualified `creditExpiresAt`.
An unknown credit spend rate leaves its points target null rather than inventing one.
The provider publishes the selected target, `forecast`, `excluded`,
`useNextAccountID`, `nextCapacityAt`, `multipleUseLast`, `launchOrder` and saved-reading metadata.
The dashboard and TV show the target and why the account goes next. Known
short-window capacity caps the target; otherwise achievable pace remains
explicitly unproved. Forecasts and reset advice read the cached ranking, with
full-provider evidence retained separately only for a filtered widget view.

A manual OpenAI banked reset is eligible when any covered allowance falls below 80%.
Plus and Business Standard cover the general five-hour and weekly allowances; Pro covers weekly.
An allowance already at 100% keeps its existing clock. If the week is partly used, the advisor still values its refill even when the five-hour
allowance establishes eligibility. If only short-window relief is known, it explains the effect without
assigning it an unmeasured weekly-point value.
Go's eligibility uses its reported monthly allowance and has no weekly-point valuation.
Companion limits retain only a recognized Codex plan category from the provider note for the same eligibility check. Check the offer in Usage when coverage is unclear.
[OpenAI reset rules](https://help.openai.com/en/articles/20001498-how-resets-work-in-codex).
Claude's general-week grant restores usable quota before its existing weekly refill. The panel advises one worthwhile application per provider
at a time, and can notify through enabled limit warnings. These are read-only
recommendations. Provider-wide refills remain detected from history and do not
count as burn.

**Launch receipts.** A launcher writes one file per agent launch to
`<storage root>/Launch Receipts/`, where the storage root is the directory the
reader uses (by default the App Group `Context Panel` directory). Name each file
`<launch time>-<random>.json` and write it atomically (write a temporary file in
that directory, then rename it). The content is:

```json
{
  "schemaVersion": 1,
  "provider": "openai",
  "accountID": "openai-0123456789abcdef",
  "launchedAt": "2026-10-07T23:50:00Z"
}
```

`accountID` is the opaque `id` of the snapshot row the launch used; `provider`
is `openai`, `anthropic` or `google`. Receipts carry no session cost, prompt,
path or credential. The reader ignores files that are malformed, over 1 KB, or
older than 24 hours; the launcher deletes its own files once they are a day old.
A single launch uses `answers.useNext`; a batch of _k_ launches uses the first
_k_ of `launchOrder`, and the receipts carry the count into the next read.

**Launchers macOS refuses the App Group.** A process with no app behind it to
carry a grant, such as a shell under a launchd-started tmux server, gets
`Operation not permitted` on the App Group store. It writes through the
installed app instead, which needs no new grant
([#873](https://github.com/cbusillo/context-panel/issues/873)):

```bash
"/Applications/Context Panel.app/Contents/MacOS/Context Panel" --record-launch --launcher supervisor < receipt.json
```

Stdin holds one receipt in the format above, with exactly those four keys; the
mode adds nothing to it. `--launcher` is a token of at most 32 lowercase
letters and digits. The mode writes `<launch time>-<launcher>-<random>.json`
atomically, deletes only that launcher's own receipts and temporary files left
by interrupted writes once they are a day old, prints the file name (not the
path) and exits 0. A receipt that is malformed,
over 1 KB, not current, or has other keys exits 64, as do invalid arguments or
unreadable stdin; a storage failure exits 1 with the reason on stderr. It writes
only to the App Group store, accepts no storage-root override, and exits before the app
interface, provider services or refresh-agent registration start. Launchers
that can write the store directly keep using the directory.

## Sources

- [OpenAI Usage API reference](https://developers.openai.com/api/reference/resources/admin/subresources/organization/subresources/usage)
- [OpenAI API rate limits](https://developers.openai.com/api/docs/guides/rate-limits#usage-tiers)
- [GPT-5.3 and GPT-5.5 in ChatGPT](https://help.openai.com/en/articles/11909943-gpt-5-in-chatgpt)
- [OpenAI o3 and o4-mini usage limits](https://help.openai.com/en/articles/9824962-openai-o1and-o1-mini-usage-limits-on-chatgpt-and-the-api)
- [Anthropic Usage and Cost API](https://platform.claude.com/docs/en/build-with-claude/usage-cost-api)
- [Anthropic API rate limits](https://docs.anthropic.com/en/api/rate-limits)
- [Claude Code authentication](https://code.claude.com/docs/en/authentication)
- [Claude usage and length limits](https://support.claude.com/en/articles/11647753-how-do-usage-and-length-limits-work)
- [Models, usage, and limits in Claude Code](https://support.claude.com/en/articles/14552983-models-usage-and-limits-in-claude-code)
- [Antigravity lifecycle hooks](https://antigravity.google/docs/hooks/)
- [Antigravity usage command](https://antigravity.google/docs/cli/commands/usage/)
- [Antigravity headless mode](https://antigravity.google/docs/cli/headless/)
- [Antigravity plans and quota windows](https://antigravity.google/docs/plans)
- [Antigravity FAQ](https://antigravity.google/docs/faq)
- [Gemini CLI authentication](https://google-gemini.github.io/gemini-cli/docs/get-started/authentication.html)
- [Gemini CLI quotas and pricing](https://google-gemini.github.io/gemini-cli/docs/quota-and-pricing.html)
- [Gemini API billing](https://ai.google.dev/gemini-api/docs/billing/)
- [Gemini API rate limits](https://ai.google.dev/gemini-api/docs/rate-limits)
- [Google Service Usage consumer quota metrics](https://cloud.google.com/service-usage/docs/reference/rest/v1beta1/services.consumerQuotaMetrics/list)
- [Google Cloud quota usage metrics](https://docs.cloud.google.com/monitoring/alerts/using-quota-metrics)
- [Cloud Billing export to BigQuery](https://cloud.google.com/billing/docs/how-to/export-data-bigquery)

## Multiple local account entries

The Mac Settings pane can add OpenAI and Claude accounts and one Antigravity
entry, and edit their local names. The overview's **All Accounts** card includes
OpenAI, Claude, and Antigravity entries even before their first successful read,
independently of widget window selection. Off, unavailable, stale, and unknown
entries remain visible. Usage and next reset dates are shown for every reported
window. Burn estimates filter both current and historical observations to the
same logical account; a window average is labeled separately from measured
history. Missing evidence stays unknown. A source-level failure applies to its
last-known members without creating an extra account lane.

Account rows use the shared app freshness policy for stale status and burn-rate
visibility. Editing an auth path keeps a draft until **Apply path** is pressed;
only applying a different path disconnects that entry's imported login. Use
**Select File** to authorize the replacement source. Typing alone does not
change the saved source or credential.

Claude entries with no connection evidence yet, or a refresh report requiring
reconnection, display **Not connected**. They do not borrow a sibling's usage
or credentials. A provider/network failure remains **Unavailable**.

| Account          | Read route                                                                     | What still needs local setup                         |
| ---------------- | ------------------------------------------------------------------------------ | ---------------------------------------------------- |
| OpenAI account 1 | Existing Codex auth file → read-only Codex usage endpoint                      | Choose its file and local name                       |
| OpenAI account 2 | Separate existing Codex auth file, or a readable member of an existing catalog | Choose its source; no active-login switching         |
| OpenAI account 3 | Separate existing Codex auth file, or a readable member of an existing catalog | Choose its source; no active-login switching         |
| Claude account 1 | Context Panel-owned OAuth credential → OAuth usage endpoint                    | Existing Context Panel connection                    |
| Claude account 2 | Independent Context Panel-owned OAuth credential → OAuth usage endpoint        | Add an entry; connect it if no credential exists yet |

These are supported routes, not proof that five live accounts are connected on
a particular machine. Context Panel does not discover private router homes,
change CLI logins, or read Claude Code credentials. OAuth setup is an explicit
user action. Disconnecting an additional Claude account touches only its own
credential key; the legacy default key belongs only to the default account.

Codex labels come from local configuration, never token email/name claims or
catalog labels. Catalog members receive stable opaque suffixes until named in
Settings. Per-member aliases are keyed by the existing hashed logical account
ID. Session-source entries use a stable local configured-account identity. A successful
source switch replaces the previous logical lanes for that entry, including
during partial refreshes; unrelated accounts remain intact.

The overview also shows numeric usage-credit balances (when reported) and all
known reset-credit expiry dates. Missing dates are counted explicitly. The
usage endpoint does not establish usage-credit expiry dates: its `credits`
object has only `has_credits`, `unlimited` and `balance` (plus message
estimates in Codex's backend schema), and Codex session logs record the same
three fields. Those say `expiry not reported` unless Chris entered the day the
provider's credits expire under Settings > Usage credits, which shows as
entered. The day is saved in the account setup file as its start, so credits
left when that day begins count as expiring unused. No recurring weekly reset or future plan entitlement is
invented. Older stored reset summaries containing only an earliest expiry remain
readable. Failed refreshes retain a reset count without presenting old dates as
current timing advice. All credit operations remain read-only.

### Per-account Codex session quota

For each OpenAI entry, choose **Select Codex Sessions** and pick that account's
`sessions` directory in the native folder picker. The current main home has
`~/.codex/sessions`; additional homes currently have their own `sessions`
directory. The mapping is saved as `codexQuotaPath` in local account configuration,
not hard-coded into discovery. **Change Sessions Folder** can repoint the entry
when the home layout changes. **Use auth file** returns to the existing adapter.
Neither action changes a CLI login. Session mode never reads or imports auth files.

The App Store app and refresh agent use the existing read-only user-selected
folder and app-scoped bookmark entitlements. Selection saves a security-scoped
bookmark; the adapter resolves it and holds access for the complete read.
Sandboxed refresh refuses an absent/currently unusable bookmark rather than
falling back to unrestricted file access. Re-select the folder if access fails.
No entitlements were added or widened.

Only bounded JSONL tails are decoded, reusing the native session discovery and
read budgets. Completed `event_msg` / `token_count` records supply primary and
weekly windows, reset timestamps, and numeric credit balance. Invalid, future,
and incomplete records are ignored. The newest valid event timestamp is kept;
repeated polling cannot make old observations fresh. Expired windows stay stale
until a new event arrives. This is observed session quota, not an active provider
poll: run Codex on that account to produce fresh data. Reset-credit expiry dates
are not established by these events and remain unknown.

Quota events have no account identity. Choose a folder used exclusively by the
named account. Shared histories or histories spanning login switches cannot
establish attribution. A directory assigned to several enabled entries is refused
for all of them, including resolved aliases, instead of showing one account's
quota in every row. Symlinked session files and directories are skipped. If
codex-skills#886 shares session history, retain separate account-attributed quota
sources or use the auth-file adapter; this reader cannot infer an account from
shared token-count events. Independent copied histories also require the user's
correct source binding. No private account-home paths or session bodies are
written to reports, logs, or repository fixtures.

When event-driven capacity is assumed after a known natural reset, its original
passed timestamp is retained and qualified as assumed in app, widget, Watch and
agent data. It is not a prediction of the next reset: future reset selection
continues to exclude dates at or before the presentation time. Unknown historical
reset dates remain unknown. Banked offer expiry is separate and never applies
a reset or changes utilization.

### Claude profile-field qualification

An operator can qualify the candidate profile fields from the signed installed
app's own existing OAuth consent:

```sh
"/Applications/Context Panel.app/Contents/MacOS/Context Panel" --claude-profile-shape
```

This checks enabled Claude entries in saved order and prints only their ordinals
and allowlisted candidate field types (including missing/null). These probes do
not establish a display contract until observed in the matching signed build.
Unknown keys, names, email values, identifiers, tokens and provider error bodies
are discarded. The command does not save a profile, add fields to snapshots,
refresh tokens, change accounts, request consent or read Claude Code storage.
Expired credentials ask for a normal app refresh before retrying; an unreadable
saved sign-in is distinct from a missing sign-in or missing existing `user:profile`
consent. Only missing sign-in calls for normal Context Panel sign-in; no new
access is implied. The diagnostic reads legacy account files without migrating
them or changing credential keys. Exit 0 means all selected profile checks passed,
1 means unavailable/partial, and 64 means invalid arguments.

Use the signed-runtime baseline and exact-build release gates before qualifying
live fields. Development command tests with synthetic credentials prove routing
and privacy only. Signed 1.0.75 qualified the shapes on October 20, 2026: all six
fields are strings for both enabled entries (#760).

### Claude account login and plan

A typed Claude account name always wins. An empty name uses the login email from
`/api/oauth/profile` everywhere the name appears, including the widget, companions
and the agent account snapshot (Director decision on #760, October 20, 2026). Until
the profile has been read, an unnamed account shows "Claude". New Claude accounts
start unnamed.

The plan label comes from a closed table of `organization_type` and
`rate_limit_tier` values: Pro, Max, Max 5x, Max 20x, Team and Enterprise. Team and
Enterprise labels add the organization name, which names the company there.
Unrecognised values show no plan, never the raw string. The plan appears in the
account detail's Plan row, through the same limit note OpenAI plans use.

Only the email and plan label are kept. Account and organization UUIDs, full and
display names, and personal organization names are dropped, and no profile value
is logged. The values are cached in Context Panel's own Keychain identity-binding
service, bound to the exact access token. Without companion identity resolution,
the profile is read once per access token and only when the saved sign-in holds
`user:profile`; with it, the existing per-refresh profile read is reused. No new
consent or access is requested.
