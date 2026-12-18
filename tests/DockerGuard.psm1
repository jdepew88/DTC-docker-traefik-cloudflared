#requires -version 5.1
# Docker safety guard for tests that run the manager against the shared Docker engine: a small docker.exe placed first
# on PATH for the process under test. Read-only commands pass through unchanged; every change must name an object of
# this test run (its prefix): containers, networks, volumes, images, Compose projects, mounted folders. Anything else -
# for example removing, stopping or reconnecting a container of another application - is refused (exit 1) and logged.
# Used by Test-AppRemoval.ps1, so a bug in a removal can never reach a container, volume or image that is not the test's.
Set-StrictMode -Version 2.0

$script:GuardSource = @'
using System; using System.Diagnostics; using System.Collections.Generic; using System.Linq;
public static class TestDockerGuard {
  static readonly HashSet<string> ReadOnly = new HashSet<string> { "ps", "inspect", "version", "info", "events", "logs", "images", "stats", "top", "port", "diff", "history", "search", "pull" };
  static readonly HashSet<string> ReadSub = new HashSet<string> { "ls", "list", "inspect", "logs", "history", "df", "info", "pull", "version", "show", "use" };
  static readonly HashSet<string> Groups = new HashSet<string> { "network", "volume", "image", "container", "system", "context", "plugin", "builder" };
  static readonly HashSet<string> ValueFlags = new HashSet<string> { "--time", "--tail", "--format", "--filter", "--signal", "--since", "--until", "--timeout",
    "--driver", "--label", "--subnet", "--gateway", "--ip-range", "--opt", "--alias", "--ip", "--ip6", "--driver-opt", "--link-local-ip", "--aux-address", "--ipam-driver", "--scope" };
  static bool Num(string t) { int n; return int.TryParse(t, out n); }
  static readonly HashSet<string> RunValueFlags = new HashSet<string> { "--pull", "--memory", "-m", "--label", "-l", "--security-opt", "--cap-drop", "--cap-add", "--entrypoint", "-e", "--env",
    "-w", "--workdir", "-u", "--user", "-p", "--publish", "--hostname", "-h", "--restart", "--add-host", "--dns", "--log-driver", "--log-opt", "--cpus", "--env-file", "--platform", "--stop-timeout", "--tmpfs", "--ulimit", "--shm-size", "--memory-swap" };
  static string Tail(string cl) {
    cl = cl.TrimStart();
    if (cl.StartsWith("\"")) { int i = cl.IndexOf('"', 1); return i < 0 ? "" : cl.Substring(i + 1).TrimStart(); }
    int s = cl.IndexOf(' '); return s < 0 ? "" : cl.Substring(s + 1).TrimStart();
  }
  static bool Ours(string t, string p) { return t.IndexOf(p, StringComparison.OrdinalIgnoreCase) >= 0; }
  static bool OursMount(string t, string p) { return Ours(t, p) || (t.IndexOf("\\traefik-validate-", StringComparison.OrdinalIgnoreCase) >= 0 && t.EndsWith(":ro")); }
  static string Targets(string[] a, int from, string p, bool firstOnly) {
    for (int i = from; i < a.Length; i++) {
      string t = a[i];
      if (t.StartsWith("-")) { if (!t.Contains("=") && (ValueFlags.Contains(t) || (!t.StartsWith("--") && i + 1 < a.Length && Num(a[i + 1])))) i++; continue; }
      if (!Ours(t, p)) return "'" + t + "' is not an object of this test";
      if (firstOnly) return null;
    }
    return null;
  }
  public static string Check(string[] a, string p) {
    if (a.Length == 0) return null;
    string c = a[0];
    if (c.StartsWith("-")) return "global options are not allowed";
    if (ReadOnly.Contains(c)) return null;
    if (c == "compose") return (a.Length > 1 && (a[1] == "version" || a[1] == "ls")) || a.Any(x => Ours(x, p)) ? null : "docker compose for another project";
    if (Groups.Contains(c)) {
      if (a.Length < 2 || ReadSub.Contains(a[1])) return null;
      if (c == "system" || c == "builder" || a[1] == "prune") return c + " " + a[1] + " affects the whole engine";
      if (c == "network" && a[1] == "create") return Ours(a[a.Length - 1], p) && !a[a.Length - 1].StartsWith("-") ? null : "a new network must be named " + p + "...";
      return Targets(a, 2, p, false);
    }
    if (c == "exec" || c == "cp") return Targets(a, 1, p, true);
    if (c == "run" || c == "create") {
      string name = null, net = null; bool rm = false;
      for (int i = 1; i < a.Length; i++) {
        string t = a[i];
        if (t == "--rm") rm = true;
        else if (t == "--name" && i + 1 < a.Length) name = a[++i]; else if (t.StartsWith("--name=")) name = t.Substring(7);
        else if ((t == "--network" || t == "--net") && i + 1 < a.Length) net = a[++i]; else if (t.StartsWith("--network=") || t.StartsWith("--net=")) net = t.Substring(t.IndexOf('=') + 1);
        else if ((t == "-v" || t == "--volume" || t == "--mount") && i + 1 < a.Length) { if (!OursMount(a[++i], p)) return "mount '" + a[i] + "' is not an object of this test"; }
        else if (t.StartsWith("--volume=") || t.StartsWith("--mount=")) { if (!OursMount(t, p)) return "mount '" + t + "' is not an object of this test"; }
        else if (t.StartsWith("-")) { if (!t.Contains("=") && RunValueFlags.Contains(t)) i++; }
        else break;
      }
      if (net != null && net != "none" && !Ours(net, p)) return "network '" + net + "' is not a network of this test";
      if (name != null) return Ours(name, p) ? null : "a new container must be named " + p + "...";
      if (rm && net != null) return null;
      return "a new container must be named " + p + "... or be a throwaway probe on a test network";
    }
    return Targets(a, 1, p, false);
  }
  public static int Main(string[] a) {
    string real = Environment.GetEnvironmentVariable("TEST_GUARD_REAL_DOCKER");
    string p = Environment.GetEnvironmentVariable("TEST_GUARD_PREFIX");
    string log = Environment.GetEnvironmentVariable("TEST_GUARD_LOG");
    if (string.IsNullOrEmpty(real) || string.IsNullOrEmpty(p)) { Console.Error.WriteLine("Test Docker guard is not configured."); return 1; }
    string why = Check(a, p);
    if (why != null) {
      Console.Error.WriteLine("Blocked by the test Docker guard: " + why + ".");
      if (!string.IsNullOrEmpty(log)) { try { System.IO.File.AppendAllText(log, DateTime.Now.ToString("s") + " BLOCKED docker " + string.Join(" ", a) + "\r\n"); } catch { } }
      return 1;
    }
    var si = new ProcessStartInfo(real, Tail(Environment.CommandLine)) { UseShellExecute = false };
    using (var pr = Process.Start(si)) { pr.WaitForExit(); return pr.ExitCode; }
  }
}
'@

# Compiles the guard into $Dir\docker.exe and checks its decisions (no Docker call). Returns the folder to put first on
# PATH; Use-DockerGuard sets the environment for a process started afterwards.
function New-DockerGuard([Parameter(Mandatory = $true)][string]$Dir) {
  New-Item -ItemType Directory -Force -Path $Dir | Out-Null
  $exe = Join-Path $Dir 'docker.exe'
  if (-not (Test-Path -LiteralPath $exe)) { Add-Type -TypeDefinition $script:GuardSource -Language CSharp -OutputAssembly $exe -OutputType ConsoleApplication }
  return $Dir
}

function Test-DockerGuardDecision([string]$Dir, [string]$Prefix, [string]$CommandLine) {
  $asm = [Reflection.Assembly]::LoadFile((Join-Path $Dir 'docker.exe'))
  $check = $asm.GetType('TestDockerGuard').GetMethod('Check')
  return $check.Invoke($null, @([string[]]@($CommandLine -split ' '), $Prefix))
}

# Environment for a process started next (Start-Process inherits it). Returns the previous values for Restore-DockerGuard.
function Use-DockerGuard([string]$Dir, [string]$Prefix, [string]$LogFile) {
  $prev = @{ PATH = $env:PATH; TEST_GUARD_REAL_DOCKER = $env:TEST_GUARD_REAL_DOCKER; TEST_GUARD_PREFIX = $env:TEST_GUARD_PREFIX; TEST_GUARD_LOG = $env:TEST_GUARD_LOG }
  $real = @(Get-Command docker -CommandType Application -ErrorAction Stop | Where-Object { $_.Source -notlike "$Dir*" } | Select-Object -First 1)[0].Source
  $env:TEST_GUARD_REAL_DOCKER = $real; $env:TEST_GUARD_PREFIX = $Prefix; $env:TEST_GUARD_LOG = $LogFile
  $env:PATH = "$Dir;$($prev.PATH)"
  return $prev
}

function Restore-DockerGuard($Previous) {
  foreach ($k in $Previous.Keys) { Set-Item -Path "env:$k" -Value $Previous[$k] -ErrorAction SilentlyContinue; if ($null -eq $Previous[$k]) { Remove-Item -Path "env:$k" -ErrorAction SilentlyContinue } }
}

Export-ModuleMember -Function New-DockerGuard, Test-DockerGuardDecision, Use-DockerGuard, Restore-DockerGuard
