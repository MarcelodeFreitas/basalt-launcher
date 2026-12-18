# Installing this launcher

Storage copy of the Basalt Windows launcher. It is kept out of the Basalt repo
because Basalt's CONTRIBUTING.md ships no run scripts ("Running, serving,
benchmarking and converting go through Basalt's own executables, never a shell,
.bat or PowerShell wrapper").

To use it with a Basalt checkout:

1. Copy `basalt.ps1`, `basalt.cmd` and `README.md` into `<checkout>\tools\basalt\`.
2. Either add `<checkout>\tools\basalt` to `PATH`, or put `basalt-forwarder.ps1`
   into a `PATH` directory under the name `basalt.ps1`. The forwarder honors
   `BASALT_REPO` (default: `%USERPROFILE%\Documents\GitHub\Basalt-Ampere`).
3. Keep the launcher's state out of git without touching tracked files: append
   `.basalt-state/` to `<checkout>\.git\info\exclude`.

Command reference: `README.md`.