# AGY Pocket full workbench
Scope: product and interaction v1.2, acceptance v0.4 (T1–T5b). Keep the DSH Go UI; use only one AGY ACP execution/state source. The signed, tablet-tested native chat preview is a reference, not a disposable development install.

| Release requirement | Current report | Gate |
|---|---|---|
| Projects, recent conversations, project notes and same-session history | Local project/chat metadata, move and immutable engine identity tested with fixtures; native chat works in the earlier preview | Wire the DSH navigation to the same ledger; exercise both project creation flows |
| Materials, provenance and permissions | Selected input/version ACL metadata in the new ledger tested; prior preview handles a single explicitly picked UTF-8 file | System picker, provider/Drive document and Android shares land in explicit project or chat; retain versions, no widening after chat move and no false receipt |
| Tasks, trace and interruption | Independent task states, validated transitions, immutable selection and reopen tested with fixtures | Real AGY interleaving, scoped stops with confirmation, Android lifecycle, manual retries and honest failures |
| Workbench output, version comparison and export | Artifact lineage metadata tested; prior preview exports one reply | Verify receipt, exact base comparison, output is accessible and original isn't overwritten; test cold restart |
| Safe update and deletion | Separate tested build preserved | Verify app ID/signature and isolated migration/rollback; keep shared or exported files; require explicit confirmation before deletion |
| Optional tools and settings | Not validated in this variant | Stage per tool from approved inputs; report unavailable dependencies honestly; no silent expansion of project data access |

A supported execution surface only: no uncontrolled autonomy on external sites, no unsupported privileges, no access to unrelated files, no secret capture. Use the official private test runtime only where authorized; no public redistribution of the embedded AGY runtime by default. No cross-device sync. No DSH-only legacy feature is presented as completed AGY behavior.

## Release delivery is mandatory
No Debug APKs for Eric. A delivered package is Flutter Release/AOT, non-debuggable,
and signed by the pinned release signer; no development kernel or Vulkan validation
layer. Run `tooling/agy-pocket/release_report.py` with the approved release certificate
fingerprint before delivery. Attach the version name/code, full APK byte size, compressed
AGY/Flutter/other runtimes and remaining asset/signing bytes, with packaging rationale.
Do not invent numbers before a candidate passes. Keep the key out of source and Library
checkpoints. Verify app identity, signing continuity, and test upgrade on isolated sample
data; the former debug-signed private preview is not a compatible upgrade target for a
differently signed APK with the same identity.

Implementation checkpoint: the DSH Composer and chat rendering now use the
Workbench ledger through the Android chat route. The drawer has projects and
Recent conversations, independent chats, and move-to-project. The old private
journal is imported once when visible to the same app storage. Success means an
ACP chat reply was received, not that an external command succeeded. Tasks have per-conversation drafts and process/stop handling (two slots),
with a read-only task history. Task replies and success receipts commit atomically.
An explicitly promoted reply becomes an immutable project-scoped or chat-scoped
text revision with a selectable base, hash-checked view/comparison, and system
document export. Project attachment/other-app intake, third-party returned binary
outputs, Android lifecycle/parallel device tests, and install/migration remain open.

The Pocket Release variant uses a separate app ID from the Debug preview and
never falls back to debug signing. Report acceptance is separate from building
an unsigned APK. An export-and-import migration between distinct app identities
must be verified independently; the Release app cannot silently read Debug data.

Material intake checkpoint: Android Documents/provider picker can copy a nonempty
file up to 1 MiB into the chat or explicitly chosen project. Same-name bytes stay
separate; digest and visibility are checked on read and task enqueue. Only chosen
UTF-8 text up to 16 KiB is eligible for the existing AGY turn attachment; storing
a binary file is not successful AGY ingestion. Other-app share target, larger
streamed files, binary AGY transport and device/provider acceptance remain open.

Android share checkpoint: one granted content document at a time. Android can
launch or bring forward Pocket as a share target. The client presents the share
without reading the stream, then reads only after explicit chat or project
selection; dismissing does not copy or transmit. Bounded local copy (1 MiB)
uses the same material store as Documents. Actual target availability,
provider grants and transfer on the tablet are not yet verified.

Staged material checkpoint: Documents and share flows each stream up to 64 MiB
into app-private staging; no full material bytes cross the Flutter channel.
Verified length and streaming SHA-256 precede publication in the ledger.
Abandoned staging is discarded, including expired scratch on restore. This is
a local-storage limit, not an engine limit. The confirmed ACP fixture still
supports only 16 KiB UTF-8, with a sanitized original basename in its resource
URI; binary engine ingestion and Android provider acceptance are not verified.

Archive checkpoint: conversation/project archive flags are reversible and
separate from deletion. Archived chats are read-only; project restore preserves
individually archived chats. Active local tasks block archival, and undispatched
queued tasks are withdrawn, not replayed, after restart. No disk files or upstream
AGY sessions are deleted.

Attachment evidence: [Antigravity ACP](https://antigravity.google/docs/ide/extensions/acp/)
documents images and embedded resources, but does not establish that this AGY
version accepts spreadsheet binary data. Keep the UI distinction between a local
copy and a supported engine attachment. Require on-device tests using synthetic
marker cells before reporting that AGY can read spreadsheets.

## Original document export
Materials and replies have distinct export controls. The document picker writes
a copy of the selected material without handing binary bytes to AGY. Export
rechecks size and SHA-256 and streams in 64 KiB chunks. Actual document provider
writeback, reopening exported files, and interruption behavior are device tests.
The ACP attachment text limit remains 16 KiB; local retention/export is not CLI receipt.

## Removing a local project
The archive menu inventories conversations, material entries, artifacts and task
records. Empty projects can be removed directly after confirmation. For archived
projects with supported records, Pocket requires a saved ZIP, reads it back to
check its exact length and SHA-256, then asks to remove the listed records.
Cancellation or a change in scope leaves the project in archive. Active or
unconfirmed task state, cross-project dependencies and unsupported backup
records block removal. Other projects, external originals, material blob bytes,
and AGY engine data are not deleted. This is record removal, not permanent
erasure or storage reclamation. Emulator QA exercised cancel, save, remove
one synthetic copy, preserve unrelated projects, and restore from that ZIP.

## Local spreadsheet excerpt
Select an imported XLSX of at most 1 MiB, choose a sheet, preview the exact
A1:H20 excerpt and explicitly attach it before a separate Google AGY send
confirmation. The binary workbook is not sent or modified. The excerpt records
the source SHA-256 and scope, and marks formulas and stored values separately.
No recomputation, styling, external links, macros, or whole-file AGY reading.

The project menu exports selected project or member-conversation material even
when the project has no chat or is archived. Selection is rechecked against
current membership before the system save dialog; no external originals, other
projects' material, or AGY state are read or altered by this route.

## Project ZIP
The project menu exports an explicitly selected snapshot (manifest and original
files) through Android's create-document dialog. References outside the
project and AGY session IDs, auth,
working directories and logs are excluded. Active tasks guard snapshots, and
oversized or inconsistent input aborts. The native writer rechecks staged ZIP
digest/size before writing; reported exceptions are not successes. Limit 128 MiB
for this route, not the long-term large-project acceptance case.

Before showing the Android save dialog, Pocket now reopens the staged project
ZIP, verifies the manifest and exact entry set, and hashes each stored original
without loading a whole file. A valid ZIP whose document hash differs from
the manifest is rejected.

From the workbench, choose **Restore from project ZIP** in Android's document
picker. Pocket checks the selected snapshot before asking for confirmation;
cancel leaves the journal unchanged. Confirming makes a separately numbered
project copy with new IDs, keeps any original project untouched, and never
restores an authenticated AGY session. The restored history is local only;
the next message starts a new AGY session. Current measured scope is an
Android emulator round trip and a separate cleared-workspace 2 MiB original
byte check, not the large-project requirement or real-device AGY acceptance.
## Large project boundary (Lenovo storage regression)
The isolated `large_project_check.dart` regression stored 17 distinct synthetic
61 MiB project materials (1,087,373,312 bytes total), reopened the ledger, and
verified every blob's length and SHA-256. Both project conversations could list
them; an unrelated conversation could not. The bounded 128 MiB ZIP refused the
oversized project before creating a staged file; all 17 records survived.
This proves aggregate local **material** storage on Lenovo, not Android
provider import at those sizes, AGY attachment, aggregate **generated
outputs**, or a large-project backup. Current output promotion saves verified
reply text; arbitrary AGY workspace files are not yet registered or exported
as results. Keep single-file intake (64 MiB local staging), selected text sent
to AGY (16 KiB; bounded XLSX excerpts separately), and the ZIP limit separate.

## Conversation output files (isolated Android verification)
The AC​P process starts in the selected conversation's workspace. For a
non-legacy conversation, Outputs can list and save explicitly selected direct
regular files in its outputs/ directory (maximum 512 MiB per file). It does not
search other workspaces, send those files to the engine, include them in project
ZIPs, or infer that an AGY run succeeded. The Android code uses directory
descriptors, an app-private temporary snapshot, and output stream readback.
App cache is resolved to its actual Android path; staging and cleanup use
that canonical cache base rather than rejecting Android's usual path alias.

The separate emulator-only instrumentation extracted and exercised the exact
native listing, stage, provider-copy and hash/readback methods. A 262,161-byte
synthetic file matched exactly and its original was unchanged; another
conversation, traversal, a symlink file or directory, and a non-file were
rejected. Android denied creation of a hard link in the harness; production
has a single-link check but that branch was not dynamically verified. This was an
in-app fixture provider and not an external DocumentsProvider or true AGY run.
Files generated by the real engine, real Google login, same-session reopen and
two in-flight task scopes still require an ARM64 device.

## Versioned project brief
Local project metadata retains up to 30 immutable brief revisions (4 KiB UTF-8
each), rejects stale edits and includes the full history in the project ZIP.
Brief-only projects are not treated as empty. A selected historical version can
be copied into a current member chat's unsent draft; there is no automatic
transmission, sharing, or permission expansion. It is editable as normal prompt
text; the task ledger does not yet pin the exact brief revision or prove AGY read
it. Synthetic tests cover reopening, stale writes, no cross-project bleed,
protection against empty removal, and ZIP restoration into a clean workspace.
Older APKs must not be used to restore new backups with new-only data.

## Attachment handoff receipts
Tasks record the exact payload name, size and SHA-256 when the App has a
verified text payload. A locally derived Excel excerpt separately records the
original filename and SHA-256, and does not claim to have transmitted the workbook.
The task UI distinguishes verified local only, attempted handoff, ACP prompt
error, and complete reply with no proof that AGY read the attachment. A restart
does not replay work. Status is deliberately never inferred from model prose.
The project ZIP now preserves a scoped receipt only when its exact payload and optional original are included. Restoring rewrites IDs and labels the receipt as import history; it grants no read proof or engine session. Text reply artifacts recover the source task only if the same scoped reply matches. Backup-first removal refuses to lose attachment evidence.
The enabled interface still accepts only one explicitly selected UTF-8 text
attachment (up to 16 KiB) or a locally previewed bounded Excel excerpt per turn.
The independent synthetic fixture proves status, isolation, version hashes and
explicit retry semantics; it does not satisfy the two-file real-engine T1a gate.
