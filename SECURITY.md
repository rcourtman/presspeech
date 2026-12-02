# Security

Presspeech is a local-only dictation tool. Presspeech does not send audio or
transcripts to a network service. The published Windows 0.1.12 prerelease does
not disable the bundled Hugging Face libraries' default usage telemetry during
model downloads; those dependency-generated events are distinct from audio or
transcript upload. It also leaves default implicit authentication enabled, so
an available Hugging Face token from `HF_TOKEN`, `HUGGING_FACE_HUB_TOKEN`, or
the local token cache may accompany a model request; those models do not
require an account token. The 0.1.12 loader also honors inherited
`HF_ENDPOINT`/`HUGGINGFACE_CO_STAGING` settings, which can change the request
destination, and may add `HF_HUB_USER_AGENT_ORIGIN` to request metadata. A
locally available token may therefore accompany a request to a configured
endpoint. Windows 0.1.13 and later fixes those settings and adds runtime-verified
telemetry and authentication opt-outs. The released 0.1.12 dependency also pins
`huggingface-hub` 1.29.0, whose telemetry-enabled header builder may request
`/api/agent-harnesses` when its local registry cache is missing or stale and
may attach an `agent/<id>` label based on inherited agent-related environment
markers. The 0.1.13 candidate disables Hub telemetry before imports and checks
that the rendered model-request headers contain no agent label; do not
attribute those controls to 0.1.12.

Published Windows 0.1.12 and 0.1.13 use the pinned `huggingface-hub` 1.29.0
HTTPX 0.28.1 client, while Windows 0.1.14 uses
`huggingface-hub` 2.4.0 with `httpx2` 2.16.2 and 0.1.15 uses 2.5.0 with `httpx2` 2.17.0; Windows 0.1.13 and later keep the
client's default `trust_env=True`. It honors
inherited `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY`, and `NO_PROXY` routing, plus
`SSL_CERT_FILE` and `SSL_CERT_DIR` CA overrides. These standard proxy and CA
settings are not cleared in 0.1.13 or later. A proxy that only tunnels HTTPS sees
connection metadata, not request contents; a TLS-inspecting HTTPS proxy whose
CA is trusted by the client can read request headers and any 0.1.12 token they
carry. The 0.1.13 and later client disables account-token authentication, but users
should still trust the proxy and certificate configuration used for model
downloads.

Already used Windows 0.1.12? If you ran a model download with a token available
and an inherited `HF_ENDPOINT` or staging setting may have sent it to a
destination you do not trust—or an untrusted TLS-inspecting HTTPS proxy could
read the request—treat the token as disclosed to that destination or proxy. A
proxy that only tunnels HTTPS cannot read the token.
Revoke the token and create a replacement at [Hugging Face Access Tokens](https://huggingface.co/settings/token).
Do not include token values in logs or support requests.

The macOS 0.3.8 build may include an inherited `HF_TOKEN`,
`HUGGING_FACE_HUB_TOKEN`, or `HUGGINGFACEHUB_API_TOKEN` in a model-download
request. Its pinned FluidAudio client also honors inherited lowercase
`https_proxy` and `http_proxy` settings. A tunnelling proxy sees connection
metadata but not HTTPS request headers; a TLS-inspecting HTTPS proxy trusted by
macOS could read any 0.3.8 token it receives. If a 0.3.8 model download ran
with a token available and an untrusted TLS-inspecting proxy could read the
request, treat that token as disclosed to the proxy: revoke it and create a
replacement at [Hugging Face Access Tokens](https://huggingface.co/settings/token).
From macOS 0.3.9, Presspeech removes inherited account-token authentication before
model loading, but still honors proxy settings. A working local model cache
does not need a planned re-download; see the
[macOS after-use guidance](https://rcourtman.github.io/presspeech/privacy.html#macos-0-3-8-after-use).
Do not include token values in logs or support requests.

The pinned macOS FluidAudio client logs an invalid inherited `https_proxy` or
`http_proxy` URL verbatim and then ignores it, which could expose proxy
credentials in a library log or allow an unintended direct model request.
The 0.3.9 implementation checks these two proxy settings before creating a model
loader and refuses to start if either lacks a parsable host and port. Its log
and alert identify only the variable name, not its value. Correct or remove a
malformed setting before relaunching. Valid proxy settings remain in effect;
this check is not a guarantee against a misconfigured or TLS-inspecting proxy.

Finished text does enter the
shared system clipboard for paste and recovery. macOS 0.3.8 can make
those entries available through Universal Clipboard; builds containing the
0.3.9 clipboard protection use AppKit's current-device-only option for every
Presspeech-created transcript entry. In those builds, a restored previous
clipboard is likewise republished for the current device only because its
original cross-device scope cannot be recovered from the snapshot. macOS
Clipboard History and arbitrary local clipboard readers remain separate
boundaries. Builds with that protection also add the standard transient,
auto-generated, and concealed markers, asking cooperating clipboard managers
not to archive or visibly expose transcript entries; these advisory markers do
not constrain arbitrary local readers.
Published Windows 0.1.12 clipboard writes can enter Windows Clipboard History
or Cloud Clipboard. The Windows 0.1.13 and later candidate adds Microsoft's
history/cloud exclusion format to transcript writes, but the current clipboard
remains available to other local software and remote-session clipboard routes
are separate boundaries. See the
[release-specific privacy guide](https://rcourtman.github.io/presspeech/privacy.html)
before sensitive dictation.

## Reporting a vulnerability

If you discover a security issue (e.g. a way the app could be coerced
into leaking transcripts, escalate privileges, or be hijacked into
performing unwanted clipboard / paste actions), please **don't open a
public issue**.

Use GitHub's private
[Report a vulnerability](https://github.com/rcourtman/presspeech/security/advisories/new)
form instead. Include the affected version and platform, the impact, and
the smallest reproduction you can provide without exposing real transcript
content. Reports stay private while the issue is investigated and a fix is
prepared.

## Trust model for app releases

The macOS archive is signed with Developer ID, notarised by Apple, and
published together with `Presspeech.zip.sha256` in an immutable GitHub
release. The release script refuses to publish unless release immutability is
enabled, uploads both files through GitHub CLI's draft-first flow, and verifies
the resulting release attestation, asset digests, and protected tag before it
updates the Homebrew Cask. Direct-download users can run
`shasum -a 256 -c Presspeech.zip.sha256`; Homebrew independently enforces the
same archive hash from the tap.

The Windows release workflow builds only an approved main commit with green
macOS and Windows CI, publishes the installer and checksum together, requires
the resulting release to be immutable, and verifies GitHub's release
attestation against both local assets. The Windows updater considers only
releases that GitHub marks immutable, then checks the published metadata,
checksum file, and installer again before launch. The Windows build remains
unsigned until a code-signing certificate is configured; release attestation
proves which immutable Presspeech release supplied the bytes, but it is not a
substitute for Authenticode publisher identity.

The Windows in-app updater also honors Python `urllib.request` proxy routing:
inherited `https_proxy`/`HTTPS_PROXY` and `no_proxy`/`NO_PROXY`, or Windows
Internet Settings when no environment proxy is set. This applies to automatic
release checks and approved installer/checksum downloads, not just model
downloads. A CONNECT-only proxy sees connection metadata but not HTTPS request
contents. A TLS-inspecting proxy trusted by the client can read or replace
GitHub's release metadata and assets together; the updater verifies their
consistency but does not independently verify the release attestation. Treat
the proxy and its CA configuration as part of the Windows update trust boundary.
No transcript or audio is sent in those update requests. See the
[network inventory](https://rcourtman.github.io/presspeech/privacy.html#windows-updater-proxy).

For source builds containing the SHA-256 dependency lock, the Windows packaging
environment is also fixed before PyInstaller runs. Its PyPI dependency graph is exact-version locked to CPython 3.12 on Windows x64,
and every selected wheel has a reviewed SHA-256 in
`windows/requirements-release.txt`. The release workflow disables dependency
resolution and source distributions while installing that lock, names the
canonical PyPI index explicitly, ignores pip option environment variables, and
disables all pip configuration files. CI verifies the same complete runtime,
including the separate CUDA pin; optional dependencies are not covered by
`pip check` alone. These build controls do not retroactively qualify older
published installers. CUDA Torch is kept on its dedicated PyTorch index at an
exact version and is installed with dependencies disabled so that index cannot
substitute another transitive package.

## What's in scope

- An unintended transcript disclosure outside the documented shared-clipboard
  boundary, including a new disk or network path.
- A way to trigger an unwanted Presspeech paste action or bypass its
  destination checks, including delivery into a different field or window.
- A bypass of release or update integrity checks that could run unapproved code.
- Privilege-escalation paths through the app bundle's launcher.
- TCC bypasses or impersonation that misuse Presspeech's granted
  permissions.

## What's out of scope

- Another same-user app reading a transcript that Presspeech deliberately put
  on the general clipboard, or an operating-system/third-party clipboard
  service retaining it, without a Presspeech-specific bypass. This is a
  documented delivery privacy boundary, not a promise of clipboard secrecy.
- Ordinary access to a user's existing Presspeech log by another process with
  the same user's file privileges, without a new Presspeech disclosure path.
- Vulnerabilities solely in upstream dependencies (please report those to
  the upstream project); a Presspeech-specific unsafe integration is in scope.
- Anything that requires the user to ship a custom build with
  transcript logging deliberately enabled — Presspeech as shipped never
  writes transcript content to disk.

## Trust model for the speech model

Presspeech's transcription is local, but speech-recognition weights may need
to be downloaded when a selected model is missing, after a cache reset, or
when an integrity retry is allowed. On macOS, that download is handled by
the upstream [FluidAudio](https://github.com/FluidInference/FluidAudio)
library, which fetches the CoreML conversion from
[`FluidInference/parakeet-tdt-0.6b-v3-coreml` on Hugging Face](https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml).
That model is derived from NVIDIA's
[`nvidia/parakeet-tdt-0.6b-v3`](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3).
The download uses HTTPS.

What that means for trust:

- The download is HTTPS, with standard macOS TLS certificate
  validation. A passive network attacker cannot tamper with the
  payload.
- FluidAudio does not verify a cryptographic checksum itself, so
  Presspeech adds its own manifest check around the v3 CoreML files it
  loads. When needed, startup downloads the model through FluidAudio,
  verifies the downloaded model bundle and vocabulary against SHA-256 hashes pinned
  in `swift/Sources/Presspeech/main.swift`, and only then asks FluidAudio
  to compile/load the models. The manifest is tied to a specific
  `FluidInference/parakeet-tdt-0.6b-v3-coreml` repository commit; a
  legitimate upstream model change must ship as an explicit Presspeech
  update with refreshed hashes from `scripts/update-model-manifest.py`.
- FluidAudio reads `REGISTRY_URL` and `MODEL_REGISTRY_URL` from the
  process environment to override the download base URL. Presspeech
  refuses to launch if either is set — they are a persistence vector
  on macOS (e.g. via a `~/Library/LaunchAgents/*.plist`
  `EnvironmentVariables` block) and Presspeech does not document them as
  a feature. If you see Presspeech refuse with this error, audit your
  LaunchAgents, shell rc files, and any parent process for an
  injected value before relaunching.
- FluidAudio also reads `HF_TOKEN`, `HUGGING_FACE_HUB_TOKEN`, and
  `HUGGINGFACEHUB_API_TOKEN` and would attach an inherited credential to
  public model requests. Presspeech has no authenticated model path. From
  macOS 0.3.9, Presspeech removes those variables from its own process before
  Foundation or FluidAudio can capture the launch environment; this does not
  change the user's shell, token store, or other processes. It logs variable
  names only, never credential values, and fails closed if a variable cannot
  be removed.

If model integrity is a hard requirement for your environment, keep
Presspeech updated so the pinned manifest stays aligned with the
maintainer-vetted upstream model commit. Pre-populating
`~/Library/Application Support/FluidAudio/Models/` from a trusted
machine is still supported; Presspeech verifies that cache before loading
it.

On Windows, each selectable model is likewise pinned to a full Hugging Face
repository commit. Windows 0.1.13 and later applies its network policy before importing
Transformers, faster-whisper, or huggingface_hub: it fixes the public
`https://huggingface.co` endpoint, disables Hub telemetry and request debug
logging, disables the hf-xet transfer client and implicit authentication,
resets inherited staging state, removes inherited User-Agent origin data, and
replaces Transformers' random
per-process request ID with the fixed non-unique value `telemetry-off`. Model
calls explicitly decline account tokens and remote model code, and Transformers
backends require safetensors weights. The packaged-app self-test verifies the
policy values cached by the actual bundled libraries so an incompatible
dependency change fails the release build. Published Windows 0.1.12 does not
independently verify model-file contents against SHA-256 and trusts the pinned
Hub snapshot and HTTPS storage path. Windows 0.1.13 and later verifies every
allowed required and present optional inference file against a SHA-256 manifest tied to the pinned
repository revisions before backend loading. A mismatch fails closed, including
when the response has the expected size; no alternate or unpinned model is
loaded. On Windows, Presspeech rehashes the reviewed files on every load rather
than trusting a metadata-only verification record. This may lengthen model
preparation. Proxy and CA overrides remain active:
they can observe request metadata or deny service, while altered model bytes are
rejected by the manifest check.

The pinned hf-xet source (1.6.0 in 0.1.12–0.1.13; 1.8.0 in 0.1.14 and later) has no verified telemetry opt-out, so Windows
0.1.13 and later instead sets `HF_HUB_DISABLE_XET=1` before Hub imports. The packaged-app
self-test checks the bundled Hub's cached setting and effective Xet availability.
Hub then uses regular HTTP downloads rather than the hf-xet transfer client. This prevents hf-xet's
separate transfer-performance telemetry, but model requests remain visible to
Hugging Face. A changed Hub download path still requires review.

Windows 0.1.13 and later resolves an explicit inference-file set for each pinned
revision, tries local-only resolution first, and permits one anonymous download
only when that snapshot or a required file is missing. Explicit offline settings
are preserved. Present malformed input and backend parsing failures do not
initiate download retries. Model construction uses local paths with local-only,
no-token and existing remote-code/safetensors restrictions. Whisper's tokenizer
and configuration are copied into a private model-lifetime directory so cache
path deletion cannot select its upstream unpinned tokenizer fallback. Weight hard
links isolate path deletion, not in-place modification. The SHA-256 manifest
check is new in the Windows 0.1.13 and later candidate and is not present in published
0.1.12.
