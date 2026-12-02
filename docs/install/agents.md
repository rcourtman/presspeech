# Install Presspeech with a shell-capable assistant

Choose the prompt for the computer where Presspeech should be installed. The
Windows prompt deliberately stops rather than weakening operating-system policy
for the unsigned release.

## macOS

```text
Install Presspeech from https://github.com/rcourtman/presspeech on this Mac.

Before choosing an install or launch path, verify the published macOS version on https://github.com/rcourtman/presspeech/releases and the deployed https://rcourtman.github.io/presspeech/install.html#direct-download guide. Use the version-pinned download only when both identify the same available release; if they disagree or the release asset is unavailable, stop and wait. The source branch, release notes, and local site metadata can be ahead of the downloadable build. Do not infer publication from those files alone.

Before installing or launching, explain the model download. Presspeech downloads its local speech model (~500-600 MB) from Hugging Face; the public model needs no account token, and from 0.3.9 Presspeech removes inherited Hugging Face account tokens from its model requests. Model downloads do not include dictation audio or transcripts. Valid inherited lowercase `https_proxy` or `http_proxy` settings still route model requests: a TLS-inspecting proxy trusted by macOS can read them, while a tunnelling proxy cannot. If the user depends on a proxy whose trust is unclear, wait. From 0.3.9, Presspeech refuses to start if either setting is malformed, naming only the variable; the user corrects or removes it before relaunching. Downloading the ZIP or installing the app without opening it does not make the model request. On a clean install, Setup waits for Download Model or Set Up Later; an existing installation with a missing model may start a download on launch. Do not inspect or display token values or proxy values, change credential settings, share logs containing them, or launch without the user's informed choice. If the user chooses to wait, skip the `open` command below and leave the app unopened. See https://rcourtman.github.io/presspeech/privacy.html#network-calls.

Before downloading or installing, run these read-only compatibility checks:
  uname -m
  sw_vers -productVersion

Stop if the Mac is not Apple Silicon (arm64) or macOS is older than 14. Do not download, install, or launch Presspeech on an unsupported Mac.

Presspeech has two notarised install paths: a direct release zip and a Homebrew Cask. After the compatibility checks pass, check whether Homebrew is already available:
  command -v brew

If Homebrew is available and the user chooses it, install with:
  brew install --cask rcourtman/presspeech/presspeech

Otherwise offer the direct notarised zip using the current version-pinned download and verification steps at https://rcourtman.github.io/presspeech/install.html#direct-download. Do not install Homebrew just for Presspeech. After verification, unzip and move Presspeech.app to Applications, but do not follow the guide's launch instruction yet. Do not run the Homebrew command when Homebrew is unavailable.

Before launching, read the installed app's version without opening it:
  plutil -extract CFBundleShortVersionString raw -o - /Applications/Presspeech.app/Contents/Info.plist
If it does not match the published version and launch decision you reviewed, stop; do not launch a different installed build. If an older 0.3.8 build is present, also point the user to https://rcourtman.github.io/presspeech/privacy.html#macos-0-3-8-after-use. The installation method alone does not establish which version is present at that path.

Only after the user makes an informed choice to launch the verified published version:
  open /Applications/Presspeech.app

After launch, Download Model in Setup starts the speech-model download and Set Up Later defers it; a valid cached model loads without another download. Before asking the user to enable Input Monitoring, explain that macOS's grant can expose typed keys; Presspeech requests keyboard events only to detect the configured hotkey and Escape to cancel an active recording, passes other keys through without saving, logging, or sending their values, and does not inspect mouse or trackpad events. Offer Apple's guide at https://support.apple.com/guide/mac-help/mchl4cedafb6/mac. Use Setup Checklist to finish the model, permissions, and hotkey readiness. The default dictation key is Right Option. Focus on setup and the first in-app test; explain that the scratchpad can still use the system clipboard and use only harmless words. Do not ask the user to star, review, or otherwise endorse the project.

A successful Try Dictation scratchpad test proves only the in-app path, not automatic paste into another app. Do not use a production field, live chat, form that can submit, or command shell as a first target. If the user asks to try another app, follow https://rcourtman.github.io/presspeech/getting-started.html#first-app with harmless words in a blank, disposable field. Count an automatic-paste pass only when the complete text appears once with no recovery notice. On macOS, a copied notice is manual recovery, not a paste pass: inspect the intended field first, then verify the clipboard still holds the complete transcript before manual paste; a later copy may have replaced it. Do not retry blindly. Use https://rcourtman.github.io/presspeech/app-compatibility.html before relying on repeated delivery to a specific app.

Only if the user asks about a future build: check GitHub Releases and the deployed install guide before describing its controls as available. Source changes alone do not make a new download available.
```

## Windows

```text
Install Presspeech from https://github.com/rcourtman/presspeech on this Windows PC.

Before installing or launching Windows 0.1.13, explain that model downloads use the network: account-token authentication and bundled Hub telemetry are disabled, while configured proxy and CA settings still apply. Review the trust of a TLS-inspecting proxy before any download. Dictation audio and transcripts are not sent in model requests. Setup asks before downloading either missing first-run default model and offers Set Up Later; a complete cached model can load without another request. The final installer Launch Presspeech option starts checked. Clear it if the user wants to wait. Do not inspect or display token values or change credential settings. For an existing 0.1.12 installation, review its historical token-safety guidance before another download. See https://rcourtman.github.io/presspeech/privacy.html#network-calls.

For an upgrade from 0.1.14 or earlier, use the installer below. The older updater only offers prereleases.

Use only the published Windows release selected by Presspeech's deployed metadata and version-pinned install guide:
  https://rcourtman.github.io/presspeech/windows.html#download-verify-run

The source branch can contain a newer unreleased candidate, so do not infer a download version from windows/config.py, release notes, or other files on main. The deployed metadata stays on a version whose installer and checksum are both public. The installer is not code-signed. Explain that before downloading; SHA-256 verification confirms that the file matches the asset published in this repository, but it is not a publisher signature.

Run these read-only checks in PowerShell:
  [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
  (Get-CimInstance Win32_OperatingSystem).Caption

Stop if the architecture is not X64. Windows 11 is recommended. If this is Windows 10, explain that general support has ended and continue only if the user confirms the PC has Extended Security Updates or an edition that remains supported.

Before downloading, explain the language and hardware split: a fresh system with usable NVIDIA CUDA selects multilingual Parakeet (~2.5 GB), while a fresh system without usable CUDA selects English-only Whisper base.en on CPU (~141 MiB). Windows 0.1.13 asks before downloading either missing first-run default model; Set Up Later defers it. Other local models remain selectable in Settings, but the multilingual alternatives are intended for a supported NVIDIA GPU. If the user needs a language other than English and does not have usable NVIDIA CUDA, show them https://rcourtman.github.io/presspeech/windows.html#language-support and ask whether they still want to continue.

Download the installer and its checksum from the same official release, then verify both the checksum-file shape and the installer hash:
  $ErrorActionPreference = 'Stop'
  $metadataUrl = 'https://rcourtman.github.io/presspeech/site-metadata.json'
  $metadata = Invoke-RestMethod -Uri $metadataUrl
  $version = [string]$metadata.windows_version
  if ($version -notmatch '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$') {
    throw 'The published Windows version is not valid. Do not download anything.'
  }
  if ([version]$version -lt [version]'0.1.13') {
    throw 'This guide requires published Windows 0.1.13 or later. Wait for the updated verified download.'
  }
  $base = "https://github.com/rcourtman/presspeech/releases/download/windows-v$version"
  $folder = Join-Path ([IO.Path]::GetTempPath()) "Presspeech-$version"
  New-Item -ItemType Directory -Force -Path $folder | Out-Null
  $installer = Join-Path $folder "Presspeech-Setup-$version-x64.exe"
  Invoke-WebRequest "$base/Presspeech-Setup-$version-x64.exe" -OutFile $installer
  Invoke-WebRequest "$base/Presspeech-Setup-$version-x64.exe.sha256" -OutFile "$installer.sha256"
  $parts = (Get-Content -LiteralPath "$installer.sha256" -Raw).Trim() -split '\s+'
  if ($parts.Count -ne 2 -or
      $parts[0] -notmatch '^[0-9a-fA-F]{64}$' -or
      $parts[1] -ne (Split-Path $installer -Leaf)) {
    throw 'The published checksum file is not valid. Do not run the installer.'
  }
  $actual = (Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash
  if ($actual -ne $parts[0]) {
    throw 'SHA-256 verification failed. Do not run the installer.'
  }
  "SHA-256 verified: $actual"

If GitHub CLI is already installed and the user is already signed in, offer an optional provenance check. Run it only with the user's approval; do not inspect or display credentials, install GitHub CLI, or sign in for this check:
  $tag = "windows-v$version"
  gh release verify $tag --repo rcourtman/presspeech
  if ($LASTEXITCODE -ne 0) {
    throw 'Release attestation verification failed; do not run the installer.'
  }
  gh release verify-asset $tag $installer --repo rcourtman/presspeech
  if ($LASTEXITCODE -ne 0) {
    throw 'Installer attestation verification failed; do not run the installer.'
  }
This checks the immutable release and the installer's signed GitHub release attestation. It is stronger provenance evidence than the checksum served beside the installer, but it does not code-sign the installer or prove the program is safe. If the user agrees to the check and either command fails, stop; do not run the installer. If the user declines or gh is unavailable, say clearly that provenance was not verified; do not claim otherwise. Let the user decide whether the repository source and matching checksum are enough, and never launch without explicit confirmation.

Before opening the installer, warn that its final "Launch Presspeech" checkbox starts checked. If the user wants to wait, they must clear it before choosing Finish; otherwise Finish launches the app. In 0.1.13, Setup still asks before the first missing-model download. Consent to install is not consent to launch.

Once the checksum succeeds and any requested attestation check also succeeds—or the user explicitly chooses checksum-only trust—show the user the installer path and verified hash. Ask for explicit confirmation before launching it with:
  Start-Process -FilePath $installer

Do not automate a security-warning choice. If Microsoft Defender SmartScreen offers More info → Run anyway, the user must decide whether to proceed after checking the source and hash. If Windows 11 Smart App Control or managed policy blocks the unsigned installer without an override, stop; do not try to circumvent that policy.

After the user completes the installer, launch Presspeech from the Start Menu only after explicit confirmation. If the user chose to wait, leave the app unopened and clear the final Launch Presspeech checkbox. Downloading the installer and checksum from GitHub does not make a model request; uncheck the installer's final "Launch Presspeech" option when waiting, and make sure the installer's final "Launch Presspeech" option was unchecked. In Windows 0.1.13, review the selected model and download size in Setup, then choose the offered download or Set Up Later. A complete cached model loads without a network request. Check Microphone explicitly opens the selected input for a short local level test; changing the selection alone does not start capture. Samples are discarded, not saved or sent. Before choosing Finish Setup, Set Up Later, or closing Setup, review startup: Start Presspeech with Windows is off for a new profile; retain existing saved choices and ask before enabling it. Hold to talk and Press to toggle are both in Setup. If the user chooses Set Up Later, leave setup incomplete. Finish Setup requires a ready model and global listener; microphone readiness is advisory. Right Alt is the default; choose F8 or another available key if Right Alt acts as AltGr. Use Try Dictation for the first in-app test with harmless words, explain that its scratchpad can use the system clipboard, and check the complete result before trying another app. Do not ask for a star, review, or endorsement.

A successful Try Dictation scratchpad test proves only the in-app path, not automatic paste into another app. Do not use a production field, live chat, form that can submit, or command shell as a first target. If the user asks to try another app, follow https://rcourtman.github.io/presspeech/getting-started.html#first-app with harmless words in a blank, disposable field. Count an automatic-paste pass only when the complete text appears once with no recovery notice. When Delivery Recovery opens, inspect the destination, then choose Copy before pasting. On Windows, a copied notice is manual recovery, not a paste pass: inspect the intended field first, then verify the clipboard still holds the complete transcript before manual paste; a later copy may have replaced it. Do not retry blindly. Use https://rcourtman.github.io/presspeech/app-compatibility.html before relying on repeated delivery to a specific app.

Native qualification limits: Windows 0.1.15 is an unsigned stable release. Physical microphone/input, GPU, target-app and hardware power-loss testing remain deferred; hosted checks do not establish those paths.

```
