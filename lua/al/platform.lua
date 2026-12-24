-- Cross-platform helpers for ALNvim.
-- Centralises OS detection and all OS-specific operations so the rest of the
-- codebase stays clean of platform conditionals.

local M = {}

M.is_windows = vim.fn.has("win32") == 1
M.is_mac     = vim.fn.has("mac")   == 1
M.is_wsl     = vim.fn.has("wsl")   == 1

-- Subdirectory under <ext>/bin/ for the current OS.
function M.bin_subdir()
  if M.is_windows then return "win32"
  elseif M.is_mac  then return "darwin"
  else                   return "linux" end
end

-- Return name with .exe appended on Windows, unchanged elsewhere.
function M.exe(name)
  return M.is_windows and (name .. ".exe") or name
end

-- Ensure a file has the execute permission bits set.
-- No-op on Windows — executability is determined by file extension, not mode bits.
function M.ensure_executable(path)
  if M.is_windows then return end
  local stat = vim.uv.fs_stat(path)
  if stat and bit.band(stat.mode, 73) == 0 then   -- 73 = 0o111 (exec bits)
    vim.uv.fs_chmod(path, bit.bor(stat.mode, 73))
  end
end

-- argv for `start` on Windows. Neovim passes a cmd.exe argv verbatim, without
-- quoting: cmd then ended the URL at its first "&" (tenant and debugging
-- context lost) and a path at its first space. So the quotes go in here.
function M.windows_start_cmd(target, browser)
  local function q(s) return '"' .. s:gsub('"', "%%22") .. '"' end
  local cmd = { "cmd", "/c", "start", '""' }
  if browser and browser ~= "" then cmd[#cmd + 1] = q(browser) end
  cmd[#cmd + 1] = q(target)
  return cmd
end

-- Open a URL in the browser.
-- @param url     URL string to open.
-- @param browser Optional browser override (from alnvim.json "browser" setting).
--                Empty string or nil means system default.
--                Linux/macOS: executable name or path (e.g. "google-chrome", "firefox").
--                macOS app name (e.g. "Google Chrome") is passed to `open -a`.
--                Windows: executable name (e.g. "chrome", "msedge", "firefox").
function M.open_url(url, browser)
  -- WSL: Linux browser names (e.g. "brave-browser") won't be installed.
  -- Walk candidates in order, use first executable one.
  if M.is_wsl then
    local env_browser = os.getenv("BROWSER")
    local wb = (browser and browser ~= "" and vim.fn.executable(browser) == 1 and browser)
            or (env_browser and vim.fn.executable(env_browser) == 1 and env_browser)
            or "/mnt/c/Windows/explorer.exe"
    vim.fn.jobstart({ wb, url }, { detach = true })
    return
  end
  if browser and browser ~= "" then
    if M.is_windows then
      vim.fn.jobstart(M.windows_start_cmd(url, browser), { detach = true })
    elseif M.is_mac then
      -- App name (no path separator) → open -a; full path → invoke directly.
      if not browser:find("/", 1, true) then
        vim.fn.jobstart({ "open", "-a", browser, url })
      else
        vim.fn.jobstart({ browser, url })
      end
    else
      vim.fn.jobstart({ browser, url })
    end
    return
  end
  -- System default
  if M.is_windows then
    vim.fn.jobstart(M.windows_start_cmd(url), { detach = true })
  elseif M.is_mac then
    vim.fn.jobstart({ "open", url })
  else
    vim.fn.jobstart({ "xdg-open", url })
  end
end

-- Extract a ZIP/VSIX archive to a destination directory.
-- @param src        source ZIP file (absolute path)
-- @param dst        destination directory (must exist)
-- @param files_glob string or table of unzip glob patterns (Linux/macOS only;
--                   Windows tar always extracts fully — subsequent glob still finds the files)
function M.extract_zip_cmd(src, dst, files_glob)
  if M.is_windows then
    -- tar.exe ships with Windows 10+ and handles ZIP archives with these flags.
    return { "tar", "-xf", src, "-C", dst }
  end
  local cmd = { "unzip", "-q", "-o", src }
  if files_glob then
    local globs = type(files_glob) == "table" and files_glob or { files_glob }
    for _, p in ipairs(globs) do
      table.insert(cmd, p)
    end
  end
  vim.list_extend(cmd, { "-d", dst })
  return cmd
end

function M.extract_zip(src, dst, files_glob)
  vim.fn.system(M.extract_zip_cmd(src, dst, files_glob))
end

-- Read one member of a ZIP archive (a .app included — its 40-byte NAVX header
-- is tolerated by both tools) to a string, without extracting to disk.
-- Returns the bytes, or nil.
function M.zip_member(src, member)
  local cmd = M.is_windows
    and { "tar", "-xOf", src, member }      -- bsdtar: -O writes the member to stdout
    or  { "unzip", "-p", src, member }      -- exits 1 on the NAVX header warning, output intact
  local ok, res = pcall(function() return vim.system(cmd, { text = false }):wait() end)
  if not ok or not res or not res.stdout or res.stdout == "" then return nil end
  return res.stdout
end

-- Create a ZIP archive from the contents of src_dir, writing to dst_file.
-- Uses Python3's built-in zipfile module — works on Linux, macOS, and Windows
-- (where the 'zip' CLI is absent but python3 is always available with AL tooling).
-- @param src_dir  directory whose contents to archive (files stored relative to this dir)
-- @param dst_file output path (.docx / .xlsx / .zip — Python doesn't care about the extension)
-- @return true on success, false on failure (check vim.v.shell_error for details)
function M.create_zip(src_dir, dst_file)
  local script = "import zipfile,os,sys;"
    .. "s,d=sys.argv[1],sys.argv[2];"
    .. "z=zipfile.ZipFile(d,'w',zipfile.ZIP_DEFLATED);"
    .. "[z.write(os.path.join(r,f),os.path.relpath(os.path.join(r,f),s))"
    .. " for r,_,fs in os.walk(s) for f in fs];"
    .. "z.close()"
  local py = M.is_windows and "python" or "python3"
  vim.fn.system({ py, "-c", script, src_dir, dst_file })
  return vim.v.shell_error == 0
end

-- Recursive directory copy used as a fallback when os.rename fails cross-device.
function M.copy_dir(src, dst)
  if M.is_windows then
    vim.fn.system({ "xcopy", src .. "\\.", dst, "/s", "/e", "/i", "/q" })
  else
    vim.fn.system({ "cp", "-r", src .. "/.", dst })
  end
end

-- Return all *.al / *.AL files under root, excluding the symbol package cache.
-- Uses vim.fn.glob so it works on both local and network (CIFS/SMB) paths on all OSes.
--
-- Two things about the exclusion:
--
--  * It must match a *path segment*, with a plain (non-pattern) search. The old
--    needle was "%.alpackages" passed with plain=true, which searches for those
--    literal characters and so never matched at all.
--  * It cannot assume ".alpackages". That path is configurable via
--    setup({ packagecachepath = … }), and the default only escapes this glob by
--    luck: vim.fn.glob("**/*") does not descend into dot-directories, so a
--    dotted cache dir is already invisible here. A cache dir *without* a
--    leading dot is not, and would otherwise be scanned as project source by
--    the PermissionSet generator and the namespace wizard.
function M.glob_al_files(root)
  local files = vim.fn.glob(root .. "/**/*.al", false, true)
  vim.list_extend(files, vim.fn.glob(root .. "/**/*.AL", false, true))

  local cache = ".alpackages"
  local al = package.loaded["al"]   -- avoid a require cycle; config is optional
  if al and al.config and al.config.packagecachepath
     and al.config.packagecachepath ~= "" then
    cache = al.config.packagecachepath
  end
  local needle = "/" .. cache:gsub("\\", "/"):gsub("^%./", ""):gsub("/+$", "") .. "/"

  -- Where file names ignore case (Windows, macOS) both globs return every file.
  local seen = {}
  return vim.tbl_filter(function(f)
    if seen[f] then return false end
    seen[f] = true
    -- glob returns backslashes on Windows; normalise before segment matching.
    local p = f:gsub("\\", "/")
    return not (p:find(needle, 1, true) or p:find("/.alpackages/", 1, true))
  end, files)
end

-- inotify instances for the current user: `{ max = n, used = n }`, or nil when
-- the platform has no inotify (Windows, macOS) or /proc cannot be read.
-- `used` counts the inotify descriptors of this user's processes, at most
-- `max`; a descriptor inherited by a child counts twice, so it is an upper
-- bound (the kernel's own per-user count is not in /proc). Every AL language
-- or MCP server holds two instances; at the limit a server fails with "The
-- configured user limit (128) on the number of inotify instances has been
-- reached". opts.proc / opts.uid are for tests.
function M.inotify(opts)
  opts = opts or {}
  if not opts.proc and (M.is_windows or M.is_mac) then return nil end
  local proc = opts.proc or "/proc"
  local f = io.open(proc .. "/sys/fs/inotify/max_user_instances", "r")
  if not f then return nil end
  local max = tonumber(f:read("*l") or "")
  f:close()
  if not max then return nil end
  local uid = opts.uid or vim.uv.getuid()
  local used = 0
  local dir = vim.uv.fs_scandir(proc)
  while dir do
    local pid = vim.uv.fs_scandir_next(dir)
    if not pid then break end
    local st = pid:match("^%d+$") and vim.uv.fs_stat(proc .. "/" .. pid)
    local fds = st and st.uid == uid and vim.uv.fs_scandir(proc .. "/" .. pid .. "/fd")
    while fds do
      local fd = vim.uv.fs_scandir_next(fds)
      if not fd then break end
      if vim.uv.fs_readlink(proc .. "/" .. pid .. "/fd/" .. fd) == "anon_inode:inotify" then
        used = used + 1
      end
    end
  end
  return { max = max, used = math.min(used, max) }
end

-- VS Code's user settings files, stable before Insiders.
function M.vscode_user_settings()
  local base
  if M.is_windows then
    base = vim.env.APPDATA or ""
  elseif vim.fn.has("mac") == 1 then
    base = vim.fn.expand("~") .. "/Library/Application Support"
  else
    base = vim.env.XDG_CONFIG_HOME or (vim.fn.expand("~") .. "/.config")
  end
  return { base .. "/Code/User/settings.json", base .. "/Code - Insiders/User/settings.json" }
end

-- Convert a path to the OS-native separator.
-- On Windows, replaces forward slashes with backslashes.
-- On Linux/macOS, returns the path unchanged.
function M.native_path(path)
  if M.is_windows then
    return (path:gsub("/", "\\"))
  end
  return path
end

-- Stderr null-redirect suitable for the current shell.
-- Use by appending to a string passed to vim.fn.system(), not to table-form jobstart.
function M.devnull()
  return M.is_windows and "2>nul" or "2>/dev/null"
end

-- Build a minimal string-array environment for the DAP adapter subprocess.
-- @param stub_dir  directory containing the no-op xdg-open stub (Linux/macOS only)
-- @return string-array env for uv.spawn, or nil to inherit the parent environment
--
-- Linux: Neovim's full env causes the adapter to SIGABRT (NVIM/LD_* vars interfere
--   with the .NET runtime). A minimal env with the stub dir at the front of PATH is
--   passed instead.
-- Windows: no SIGABRT risk — return nil so the adapter inherits the parent env normally.
-- extra: { KEY = value } added to the adapter's environment — the on-prem
-- UserPassword credentials (BC_SERVER_USERNAME / BC_SERVER_PASSWORD).
function M.adapter_env(stub_dir, extra)
  if M.is_windows then
    -- nil = inherit Neovim's environment, which Windows needs intact. With
    -- extras, inherit explicitly: a non-nil env replaces the child's whole
    -- environment, it does not add to it.
    if not extra or vim.tbl_isempty(extra) then return nil end
    local env = {}
    for k, v in pairs(vim.fn.environ()) do
      if extra[k] == nil then env[#env + 1] = k .. "=" .. v end
    end
    for k, v in pairs(extra) do env[#env + 1] = k .. "=" .. v end
    return env
  end
  local sys_path = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
  local env = {
    "PATH="  .. stub_dir .. ":" .. sys_path,
    "HOME="  .. (os.getenv("HOME")   or "/root"),
    "TMPDIR=" .. (os.getenv("TMPDIR") or "/tmp"),
    "LANG="  .. (os.getenv("LANG")   or "C.UTF-8"),
  }
  for _, k in ipairs({ "DISPLAY", "WAYLAND_DISPLAY", "DBUS_SESSION_BUS_ADDRESS",
                        "XDG_RUNTIME_DIR", "DOTNET_ROOT" }) do
    local v = os.getenv(k)
    if v and v ~= "" then table.insert(env, k .. "=" .. v) end
  end
  for k, v in pairs(extra or {}) do table.insert(env, k .. "=" .. v) end
  return env
end

return M
