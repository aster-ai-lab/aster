# Core and ACP 9.4.11 and Aster CLI 0.5.12

This maintenance release updates the package versions and corrects the
repository guidance for command execution. Runtime behavior is unchanged
from Core and ACP 9.4.10 and CLI 0.5.11.

Core runs shell commands directly on the host with the permissions of the
running process. The host runner manages cancellation, process cleanup,
and output limits without providing OS-level sandbox isolation.

For the terminal UI, install the CLI 0.5.12 archive for your platform.
It includes the matching ACP 9.4.11 companion and offline embedding assets.
