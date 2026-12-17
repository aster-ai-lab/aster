# Core and ACP 9.4.14 and Aster CLI 0.5.15

Resubmitting the same objective with `/goal` now follows `/goal resume`.
It keeps the accepted plan and remaining execution budget. Paused goals
resume, while completed and cancelled goals stay closed.

Entering a different objective leaves the existing goal intact. The message
now explains how to continue the original goal or use `/new` to start another.
The ACP refusal code remains available to clients.

Install CLI 0.5.15 to get the terminal UI and matching ACP 9.4.14 companion.
Core shares the ACP patch version.
