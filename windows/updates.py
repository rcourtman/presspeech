"""Privacy-safe, checksum-verified Windows release updates."""

import base64
import contextlib
import hashlib
import json
import os
import re
import subprocess
import tempfile
import urllib.parse
import urllib.request


# Use GitHub's maximum page size and traverse only its canonical release-list
# pages.  macOS and Windows share the repository, so silently stopping at the
# first 100 releases would eventually make a supported Windows update invisible.
RELEASES_API = (
    "https://api.github.com/repos/rcourtman/presspeech/releases?per_page=100")
RELEASES_API_PATH = "/repos/rcourtman/presspeech/releases"
MAX_RELEASE_PAGES = 10
USER_AGENT = "presspeech-windows-update-check"
API_VERSION = "2026-03-10"
VERSION_COMPONENT_RE = r"(0|[1-9][0-9]*)"
TAG_RE = re.compile(
    r"^windows-v%s\.%s\.%s$" % ((VERSION_COMPONENT_RE,) * 3))
PLAIN_VERSION_RE = re.compile(
    r"^%s\.%s\.%s$" % ((VERSION_COMPONENT_RE,) * 3))
INSTALLER_NAME_RE = re.compile(
    r"^Presspeech-Setup-%s\.%s\.%s-x64\.exe$" %
    ((VERSION_COMPONENT_RE,) * 3))
PARTIAL_INSTALLER_NAME_RE = re.compile(
    r"^(Presspeech-Setup-%s\.%s\.%s-x64\.exe)\."
    r"[A-Za-z0-9_-]{1,64}\.part$" % ((VERSION_COMPONENT_RE,) * 3))
CHECKSUM_RE = re.compile(r"^([0-9a-fA-F]{64})\s+\*?(.+?)\s*$")
ALLOWED_DOWNLOAD_HOSTS = {
    "github.com",
    "objects.githubusercontent.com",
    "release-assets.githubusercontent.com",
}
UPDATE_DIRECTORY_PREFIX = "Presspeech-update-"
# GitHub release assets must be smaller than 2 GiB. Reject a larger claimed
# size at selection and again at transfer/launch so a hostile response cannot
# stream an effectively unlimited amount into the user's temp drive.
MAX_INSTALLER_BYTES = 2 * 1024 * 1024 * 1024


class UpdateError(RuntimeError):
    """Curated update failure that is safe to present in the UI."""

    pass


class UpdateInstallBusy(UpdateError):
    """A local dictation must be resolved before an update exits the app."""


def user_facing_error(error, fallback):
    """Return a curated updater error, never an arbitrary exception string.

    UpdateError messages are authored by the updater or app install guard and
    must not interpolate network, filesystem, or operating-system details.
    """
    if isinstance(error, UpdateError):
        return str(error)
    return fallback


def parse_version(value):
    """Return an X.Y.Z tuple from a version or windows-vX.Y.Z tag."""
    value = str(value or "").strip()
    match = TAG_RE.fullmatch(value)
    if match:
        return tuple(int(part) for part in match.groups())
    match = PLAIN_VERSION_RE.fullmatch(value)
    if not match:
        raise ValueError("invalid version: %s" % value)
    return tuple(int(part) for part in match.groups())


def _published_assets(release, expected_names):
    """Return the exact uploaded asset set, or None for malformed metadata."""
    assets = release.get("assets")
    if not isinstance(assets, list) or len(assets) != len(expected_names):
        return None
    assets_by_name = {}
    for asset in assets:
        if not isinstance(asset, dict) or asset.get("state") != "uploaded":
            return None
        name = asset.get("name")
        if (not isinstance(name, str) or name not in expected_names or
                name in assets_by_name):
            return None
        assets_by_name[name] = asset
    return assets_by_name if set(assets_by_name) == expected_names else None


def _canonical_asset_url(tag, name):
    return (
        "https://github.com/rcourtman/presspeech/releases/download/%s/%s"
        % (tag, name)
    )


def select_update(releases, current_version):
    """Select the newest complete, immutable Windows release newer than current."""
    current = parse_version(current_version)
    candidates = []
    for release in releases:
        if (not isinstance(release, dict) or release.get("draft") is not False or
                release.get("prerelease") is not False or
                release.get("immutable") is not True):
            continue
        # parse_version also accepts the installed app's plain X.Y.Z value.
        # A release in this shared macOS/Windows repository must instead use
        # the exact platform tag produced by the Windows release workflow.
        tag = release.get("tag_name")
        if not isinstance(tag, str) or TAG_RE.fullmatch(tag) is None:
            continue
        try:
            version = parse_version(tag)
        except ValueError:
            continue
        if version <= current:
            continue
        version_text = ".".join(str(part) for part in version)
        installer_name = "Presspeech-Setup-%s-x64.exe" % version_text
        checksum_name = installer_name + ".sha256"
        assets = _published_assets(release, {installer_name, checksum_name})
        if assets is None:
            continue
        installer = assets.get(installer_name)
        checksum = assets.get(checksum_name)
        installer_url = installer.get("browser_download_url", "")
        checksum_url = checksum.get("browser_download_url", "")
        if (installer_url != _canonical_asset_url(tag, installer_name) or
                checksum_url != _canonical_asset_url(tag, checksum_name)):
            continue
        try:
            _checked_download_url(installer_url)
            _checked_download_url(checksum_url)
            installer_size = int(installer.get("size", 0) or 0)
            checksum_size = int(checksum.get("size", 0) or 0)
        except (UpdateError, TypeError, ValueError, OverflowError):
            continue
        installer_digest = str(installer.get("digest", ""))
        checksum_digest = str(checksum.get("digest", ""))
        if (installer_size <= 0 or installer_size >= MAX_INSTALLER_BYTES or
                checksum_size <= 0 or checksum_size > 8192 or
                not re.fullmatch(
                    r"sha256:[0-9a-fA-F]{64}", installer_digest) or
                not re.fullmatch(
                    r"sha256:[0-9a-fA-F]{64}", checksum_digest)):
            continue
        candidates.append((version, {
            "version": version_text,
            "tag": tag,
            "release_url": release.get("html_url", ""),
            "body": release.get("body", ""),
            "installer_name": installer_name,
            "installer_url": installer_url,
            "installer_size": installer_size,
            "installer_digest": installer_digest.partition(":")[2].lower(),
            "checksum_url": checksum_url,
            "checksum_size": checksum_size,
            "checksum_digest": checksum_digest.partition(":")[2].lower(),
        }))
    return max(candidates, key=lambda item: item[0])[1] if candidates else None


def _request(url):
    return urllib.request.Request(
        url,
        headers={
            "Accept": "application/vnd.github+json",
            "User-Agent": USER_AGENT,
            "X-GitHub-Api-Version": API_VERSION,
        },
    )


def _checked_releases_page_url(url, expected_page):
    """Accept only the next canonical page of Presspeech release metadata."""
    parsed = urllib.parse.urlparse(url)
    try:
        port = parsed.port
    except ValueError as exc:
        raise UpdateError("GitHub returned an invalid release pagination URL") from exc
    query = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
    if (parsed.scheme != "https" or parsed.hostname != "api.github.com" or
            port is not None or parsed.username is not None or
            parsed.password is not None or parsed.path != RELEASES_API_PATH or
            parsed.params or parsed.fragment or
            query != {"per_page": ["100"], "page": [str(expected_page)]}):
        raise UpdateError("GitHub returned an unexpected release pagination URL")
    # Do not carry an API-supplied spelling or query order into the next request.
    return "%s&page=%d" % (RELEASES_API, expected_page)


def _next_releases_page(link_header, expected_page):
    """Return a validated rel=next target from GitHub's Link header."""
    if not link_header:
        return None
    next_targets = []
    for part in str(link_header).split(","):
        match = re.match(r"^\s*<([^<>]+)>\s*(.*)$", part)
        if not match:
            raise UpdateError("GitHub returned an invalid release pagination header")
        relations = []
        for parameter in match.group(2).split(";"):
            name, separator, value = parameter.strip().partition("=")
            if separator and name.lower() == "rel":
                relations.extend(value.strip().strip('"').split())
        if "next" in relations:
            next_targets.append(match.group(1))
    if len(next_targets) > 1:
        raise UpdateError("GitHub returned ambiguous release pagination metadata")
    if not next_targets:
        return None
    return _checked_releases_page_url(next_targets[0], expected_page)


def _checked_download_url(url):
    parsed = urllib.parse.urlparse(url)
    try:
        port = parsed.port
    except ValueError as exc:
        raise UpdateError("release asset uses an unexpected download host") from exc
    if (parsed.scheme != "https" or
            parsed.hostname not in ALLOWED_DOWNLOAD_HOSTS or
            parsed.username is not None or parsed.password is not None or
            port not in (None, 443)):
        raise UpdateError("release asset uses an unexpected download host")
    return url


class _ReleaseRedirectHandler(urllib.request.HTTPRedirectHandler):
    """Keep every release-asset redirect on an approved HTTPS origin."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        _checked_download_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


class _UpdateAPIRedirectHandler(urllib.request.HTTPRedirectHandler):
    """The fixed GitHub API request has no legitimate redirect target."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        raise UpdateError("GitHub redirected the update check unexpectedly")


def _configured_proxy_opener(redirect_handler):
    """Use the user's urllib/Windows proxy configuration, not a hidden route.

    An explicit ProxyHandler preserves urllib's existing environment and, on
    Windows, Internet Settings behavior. The redirect handler still checks
    the *destination URL* on every hop; a proxy is a separate trust boundary
    disclosed in the network inventory. Neither path sends dictation content.
    """
    return urllib.request.build_opener(
        urllib.request.ProxyHandler(), redirect_handler).open


def _open_release_asset(request, opener, timeout):
    # urlopen validates neither intermediate redirect schemes nor hosts.
    # Injected openers keep unit tests offline.
    if opener is None:
        opener = _configured_proxy_opener(_ReleaseRedirectHandler())
    return opener(request, timeout=timeout)


def _open_update_api(request, opener, timeout):
    if opener is None:
        opener = _configured_proxy_opener(_UpdateAPIRedirectHandler())
    return opener(request, timeout=timeout)


def fetch_update(current_version, opener=None, timeout=15):
    """Query public GitHub releases without sending app or device identity."""
    releases = []
    page_url = RELEASES_API
    for page in range(1, MAX_RELEASE_PAGES + 1):
        try:
            with _open_update_api(_request(page_url), opener, timeout) as response:
                final_url = getattr(response, "geturl", lambda: page_url)()
                if final_url != page_url:
                    raise UpdateError("GitHub redirected the update check unexpectedly")
                payload = response.read(2 * 1024 * 1024 + 1)
                headers = getattr(response, "headers", None)
                link_header = headers.get("Link") if headers is not None else None
        except Exception as exc:
            if isinstance(exc, UpdateError):
                raise
            raise UpdateError("could not check GitHub releases") from None
        if len(payload) > 2 * 1024 * 1024:
            raise UpdateError("GitHub release response was unexpectedly large")
        try:
            page_releases = json.loads(payload.decode("utf-8"))
        except (UnicodeDecodeError, ValueError) as exc:
            raise UpdateError("GitHub returned an invalid release response") from exc
        if not isinstance(page_releases, list):
            raise UpdateError("GitHub release response was not a list")
        releases.extend(page_releases)
        next_page = _next_releases_page(link_header, page + 1)
        if next_page is None:
            break
        if page == MAX_RELEASE_PAGES:
            raise UpdateError("GitHub release listing exceeded the safe page limit")
        page_url = next_page
    return select_update(releases, current_version)


def parse_checksum(text, expected_name):
    for line in text.splitlines():
        match = CHECKSUM_RE.fullmatch(line.strip())
        if match and match.group(2) == expected_name:
            return match.group(1).lower()
    raise UpdateError("release checksum did not name the expected installer")


def _read_checksum(update, opener, timeout):
    url = _checked_download_url(update["checksum_url"])
    try:
        expected_size = int(update.get("checksum_size", 0) or 0)
    except (TypeError, ValueError, OverflowError) as exc:
        raise UpdateError("release checksum metadata was invalid") from exc
    expected_digest = str(update.get("checksum_digest", "")).lower()
    if (expected_size <= 0 or expected_size > 8192 or
            not re.fullmatch(r"[0-9a-f]{64}", expected_digest)):
        raise UpdateError("release checksum metadata was invalid")
    try:
        with _open_release_asset(_request(url), opener, timeout) as response:
            final_url = getattr(response, "geturl", lambda: url)()
            _checked_download_url(final_url)
            payload = response.read(expected_size + 1)
    except UpdateError:
        raise
    except Exception:
        raise UpdateError("could not download the release checksum") from None
    if len(payload) != expected_size:
        raise UpdateError("release checksum size did not match the release")
    if hashlib.sha256(payload).hexdigest().lower() != expected_digest:
        raise UpdateError("release checksum SHA-256 verification failed")
    try:
        return parse_checksum(payload.decode("ascii"), update["installer_name"])
    except UnicodeDecodeError as exc:
        raise UpdateError("release checksum was not plain text") from exc


def _installer_metadata(update, installer_path):
    expected_name = str(update.get("installer_name", ""))
    expected_digest = str(update.get("installer_digest", "")).lower()
    expected_size = update.get("installer_size")
    if (not expected_name or os.path.basename(installer_path) != expected_name or
            type(expected_size) is not int or
            not 0 < expected_size < MAX_INSTALLER_BYTES or
            not re.fullmatch(r"[0-9a-f]{64}", expected_digest)):
        raise UpdateError("installer metadata was invalid")
    return expected_size, expected_digest


@contextlib.contextmanager
def _open_locked_installer(installer_path):
    """Open a Windows file and its parent while denying path replacement."""
    if os.name != "nt":
        with open(installer_path, "rb") as handle:
            yield handle
        return

    # Keep native handles open across CreateProcess. The file handle denies
    # write/delete sharing, while the directory handle denies delete sharing
    # so the parent cannot be renamed and replaced underneath the approved
    # pathname. Both still allow the access Windows needs to load the EXE.
    import ctypes
    import msvcrt
    from ctypes import wintypes

    generic_read = 0x80000000
    file_share_read = 0x00000001
    file_share_write = 0x00000002
    open_existing = 3
    file_attribute_normal = 0x00000080
    file_flag_open_reparse_point = 0x00200000
    file_flag_backup_semantics = 0x02000000
    file_attribute_directory = 0x00000010
    file_attribute_reparse_point = 0x00000400
    invalid_handle_value = ctypes.c_void_p(-1).value

    class ByHandleFileInformation(ctypes.Structure):
        _fields_ = [
            ("file_attributes", wintypes.DWORD),
            ("creation_time", wintypes.FILETIME),
            ("last_access_time", wintypes.FILETIME),
            ("last_write_time", wintypes.FILETIME),
            ("volume_serial_number", wintypes.DWORD),
            ("file_size_high", wintypes.DWORD),
            ("file_size_low", wintypes.DWORD),
            ("number_of_links", wintypes.DWORD),
            ("file_index_high", wintypes.DWORD),
            ("file_index_low", wintypes.DWORD),
        ]

    kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)
    create_file = kernel32.CreateFileW
    create_file.argtypes = [
        wintypes.LPCWSTR,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.LPVOID,
        wintypes.DWORD,
        wintypes.DWORD,
        wintypes.HANDLE,
    ]
    create_file.restype = wintypes.HANDLE
    get_information = kernel32.GetFileInformationByHandle
    get_information.argtypes = [
        wintypes.HANDLE,
        ctypes.POINTER(ByHandleFileInformation),
    ]
    get_information.restype = wintypes.BOOL
    close_handle = kernel32.CloseHandle
    close_handle.argtypes = [wintypes.HANDLE]
    close_handle.restype = wintypes.BOOL

    parent_handle = create_file(
        os.path.dirname(os.path.abspath(installer_path)),
        0,
        file_share_read | file_share_write,
        None,
        open_existing,
        file_flag_open_reparse_point | file_flag_backup_semantics,
        None,
    )
    if parent_handle == invalid_handle_value:
        raise ctypes.WinError(ctypes.get_last_error())
    installer_handle = None
    try:
        information = ByHandleFileInformation()
        if not get_information(parent_handle, ctypes.byref(information)):
            raise ctypes.WinError(ctypes.get_last_error())
        if (not information.file_attributes & file_attribute_directory or
                information.file_attributes & file_attribute_reparse_point):
            raise UpdateError("verified installer is no longer available")

        installer_handle = create_file(
            installer_path,
            generic_read,
            file_share_read,
            None,
            open_existing,
            file_attribute_normal | file_flag_open_reparse_point,
            None,
        )
        if installer_handle == invalid_handle_value:
            installer_handle = None
            raise ctypes.WinError(ctypes.get_last_error())
        information = ByHandleFileInformation()
        if not get_information(installer_handle, ctypes.byref(information)):
            raise ctypes.WinError(ctypes.get_last_error())
        if information.file_attributes & (
                file_attribute_directory | file_attribute_reparse_point):
            raise UpdateError("verified installer is no longer available")
        file_descriptor = msvcrt.open_osfhandle(
            installer_handle, os.O_RDONLY | os.O_BINARY)
        installer_handle = None
        with os.fdopen(file_descriptor, "rb") as handle:
            yield handle
    finally:
        if installer_handle is not None:
            close_handle(installer_handle)
        close_handle(parent_handle)


@contextlib.contextmanager
def locked_verified_installer(update, installer_path):
    """Hold a verified installer immutable through process creation."""
    expected_size, expected_digest = _installer_metadata(
        update, installer_path)
    try:
        if os.name != "nt" and (
                os.path.islink(installer_path) or
                os.path.islink(os.path.dirname(os.path.abspath(installer_path)))):
            raise UpdateError("verified installer is no longer available")
        with _open_locked_installer(installer_path) as handle:
            if os.fstat(handle.fileno()).st_size != expected_size:
                raise UpdateError("installer changed after verification")
            digest = hashlib.sha256()
            while True:
                block = handle.read(1024 * 1024)
                if not block:
                    break
                digest.update(block)
            if digest.hexdigest().lower() != expected_digest:
                raise UpdateError("installer changed after verification")
            yield
    except UpdateError:
        raise
    except OSError as exc:
        raise UpdateError("could not revalidate the installer") from exc


def verify_installer(update, installer_path):
    """Revalidate an approved installer path without launching it."""
    with locked_verified_installer(update, installer_path):
        pass


def schedule_installer_cleanup(installer_path, launcher=None):
    """Remove an in-app update after Windows releases the running image."""
    installer_path = os.path.abspath(installer_path)
    directory = os.path.dirname(installer_path)
    temp_root = os.path.abspath(tempfile.gettempdir())
    if (os.path.normcase(os.path.dirname(directory)) !=
            os.path.normcase(temp_root) or
            not os.path.basename(directory).startswith(
                UPDATE_DIRECTORY_PREFIX) or
            not INSTALLER_NAME_RE.fullmatch(os.path.basename(installer_path))):
        raise UpdateError("refusing to clean an unexpected installer directory")

    # Presspeech exits with os._exit() after CreateProcess succeeds because
    # native CUDA threads cannot be finalized reliably. A detached system
    # helper therefore owns the downloaded installer cleanup. It retries while
    # the running image is locked, removes only the verified installer, and
    # removes the directory only if it is then empty.
    quoted_path = installer_path.replace("'", "''")
    script = (
        "$installer = '%s'; "
        "$directory = [IO.Path]::GetDirectoryName($installer); "
        "for ($attempt = 0; $attempt -lt 3600; $attempt++) { "
        "Remove-Item -LiteralPath $installer -Force "
        "-ErrorAction SilentlyContinue; "
        "if (-not (Test-Path -LiteralPath $installer)) { "
        "Remove-Item -LiteralPath $directory -Force "
        "-ErrorAction SilentlyContinue; break }; "
        "Start-Sleep -Seconds 1 }"
    ) % quoted_path
    encoded = base64.b64encode(script.encode("utf-16le")).decode("ascii")
    command = [
        "powershell.exe",
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-WindowStyle", "Hidden",
        "-EncodedCommand", encoded,
    ]
    launch = launcher or subprocess.Popen
    return launch(
        command,
        close_fds=True,
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )


def schedule_abandoned_download_cleanup(partial_path, launcher=None):
    """Remove one interrupted in-app download after Presspeech hard-exits."""
    partial_path = os.path.abspath(partial_path)
    directory = os.path.dirname(partial_path)
    temp_root = os.path.abspath(tempfile.gettempdir())
    partial_name = os.path.basename(partial_path)
    match = PARTIAL_INSTALLER_NAME_RE.fullmatch(partial_name)
    if (os.path.normcase(os.path.dirname(directory)) !=
            os.path.normcase(temp_root) or
            not os.path.basename(directory).startswith(
                UPDATE_DIRECTORY_PREFIX) or
            match is None):
        raise UpdateError("refusing to clean an unexpected download path")
    installer_path = os.path.join(directory, match.group(1))

    # The worker normally removes its random staging file in its exception
    # path. Presspeech must nevertheless use os._exit() because CUDA runtime
    # threads do not finalize reliably. If a network read has not returned by
    # then, a detached helper retries the two exact paths the worker can own:
    # its random partial and the verified final name it may race to create.
    quoted_partial = partial_path.replace("'", "''")
    quoted_installer = installer_path.replace("'", "''")
    script = (
        "$partial = '%s'; $installer = '%s'; "
        "$directory = [IO.Path]::GetDirectoryName($partial); "
        "for ($attempt = 0; $attempt -lt 120; $attempt++) { "
        "Remove-Item -LiteralPath $partial -Force "
        "-ErrorAction SilentlyContinue; "
        "Remove-Item -LiteralPath $installer -Force "
        "-ErrorAction SilentlyContinue; "
        "if ((-not (Test-Path -LiteralPath $partial)) -and "
        "(-not (Test-Path -LiteralPath $installer))) { "
        "Remove-Item -LiteralPath $directory -Force "
        "-ErrorAction SilentlyContinue; break }; "
        "Start-Sleep -Seconds 1 }"
    ) % (quoted_partial, quoted_installer)
    encoded = base64.b64encode(script.encode("utf-16le")).decode("ascii")
    command = [
        "powershell.exe",
        "-NoLogo",
        "-NoProfile",
        "-NonInteractive",
        "-WindowStyle", "Hidden",
        "-EncodedCommand", encoded,
    ]
    launch = launcher or subprocess.Popen
    return launch(
        command,
        close_fds=True,
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )


def download_update(update, destination=None, progress=None,
                    opener=None, timeout=30, cancelled=None, staging=None):
    """Download an installer atomically and verify its published SHA-256."""
    if cancelled is not None and cancelled():
        raise UpdateError("installer download was cancelled")
    url = _checked_download_url(update["installer_url"])
    _checked_download_url(update["checksum_url"])
    installer_name = update.get("installer_name")
    if (not isinstance(installer_name, str) or
            INSTALLER_NAME_RE.fullmatch(installer_name) is None):
        raise UpdateError("installer metadata was invalid")
    destination = destination or tempfile.gettempdir()
    final_path = os.path.join(destination, installer_name)
    # Selection already checks the release metadata, but the transfer is the
    # resource boundary: it must never interpret a missing/zero size as an
    # unlimited stream or accept a sidecar without the installer API digest.
    expected_size, api_digest = _installer_metadata(update, final_path)
    os.makedirs(destination, exist_ok=True)
    checksum = _read_checksum(update, opener, timeout)
    if cancelled is not None and cancelled():
        raise UpdateError("installer download was cancelled")
    if api_digest != checksum:
        raise UpdateError("GitHub asset digest and checksum file disagree")
    digest = hashlib.sha256()
    downloaded = 0
    partial_path = None
    partial_fd = None
    try:
        with _open_release_asset(_request(url), opener, timeout) as response:
            final_url = getattr(response, "geturl", lambda: url)()
            _checked_download_url(final_url)
            if cancelled is not None and cancelled():
                raise UpdateError("installer download was cancelled")
            # An exclusive random staging file prevents a pre-created link at
            # the old predictable .part path from redirecting/truncating some
            # other user-writable file when the download starts.
            partial_fd, partial_path = tempfile.mkstemp(
                prefix=update["installer_name"] + ".",
                suffix=".part",
                dir=destination,
            )
            if staging is not None:
                staging(partial_path)
            output = os.fdopen(partial_fd, "wb")
            partial_fd = None
            with output:
                while True:
                    if cancelled is not None and cancelled():
                        raise UpdateError("installer download was cancelled")
                    # The release API's size is part of the verified asset
                    # metadata. Read one sentinel byte beyond it so a broken or
                    # hostile response cannot fill the temp drive before the size
                    # mismatch is rejected.
                    read_size = min(1024 * 1024, expected_size - downloaded + 1)
                    block = response.read(read_size)
                    if not block:
                        break
                    if cancelled is not None and cancelled():
                        raise UpdateError("installer download was cancelled")
                    downloaded += len(block)
                    if downloaded > expected_size:
                        raise UpdateError(
                            "installer download exceeded the release size")
                    output.write(block)
                    digest.update(block)
                    if progress is not None:
                        progress(downloaded, expected_size)
        if downloaded != expected_size:
            raise UpdateError("installer download size did not match the release")
        if digest.hexdigest().lower() != checksum:
            raise UpdateError("installer SHA-256 verification failed")
        if cancelled is not None and cancelled():
            raise UpdateError("installer download was cancelled")
        os.replace(partial_path, final_path)
        return final_path
    except Exception as exc:
        if partial_fd is not None:
            try:
                os.close(partial_fd)
            except OSError:
                pass
        try:
            if partial_path is not None:
                os.remove(partial_path)
        except OSError:
            pass
        if isinstance(exc, UpdateError):
            raise
        raise UpdateError("could not download the installer") from None
