# Ring -1: PreKernel (`autoexec/prekernel/`)

Scripts placed in `prekernel/` execute synchronously at Frame 0 **before** Ring 0 (`kernel/`), while `getgenv()` is completely untouched.

- **`OmniTrace.lua`** (`Shift + F6`): Capability-membrane & metamethod behavioral telemetry tracer for runtime diagnostics, remote inspection, and VM analysis.
