// The build selects the Windows import on Windows targets, in an isolated
// project. Every exported handle is closed by the owner on the same path.
import .posix;
import .duplex_posix;
import .child_posix;
import .winargv;
import .volumes_macos;
import .directory_posix;
import .self_macos;
