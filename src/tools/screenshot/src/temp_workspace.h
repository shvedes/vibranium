#pragma once

#include <QString>

namespace vb {

// Owns the per-flow private directory under
// $XDG_RUNTIME_DIR/vibranium/screenshot/<flowid>/ for the life of one
// invocation. The flow directory carries a pid
// file with the owner pid and its process start time; init sweeps flow
// directories whose recorded owner is dead.
class TempWorkspace {
public:
    TempWorkspace() = default;
    ~TempWorkspace();

    TempWorkspace(const TempWorkspace &) = delete;
    TempWorkspace &operator=(const TempWorkspace &) = delete;

    bool init(QString *error);
    QString path(const QString &name) const;
    const QString &dir() const { return dir_; }
    void cleanup();

private:
    void sweepStale();

    QString base_;
    QString dir_;
    bool active_ = false;
};

} // namespace vb
