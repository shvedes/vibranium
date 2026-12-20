#pragma once

// Headless stdio backend entry for the picker portal. It runs the
// protocol-1 FsBackend/Dispatcher on stdin/stdout without a window,
// session name or control socket.
int fileManagerBackendMain(int argc, char **argv);
