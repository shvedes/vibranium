#pragma once

#include "cancel.h"

#include <QByteArray>
#include <QJsonObject>
#include <QString>

// Detailed repository facts for a local folder whose direct child is a
// `.git` folder. The shape and JSON keys match the clipboard probe
// (src/services/clipboard/src/probe.h), and libgit2 reads the repository
// in-process: there is no git child process or shell.
struct GitInfo {
    QString branch;
    QString upstream;
    qint64 ahead = 0;
    qint64 behind = 0;
    bool gone = false;
    bool detached = false;
    qint64 staged = 0;
    qint64 unstaged = 0;
    QString oid;
    QString chash;
    QString csubject;
    QString cauthor;
    QString cemail;
    QString ctime;
    QString remote;
};

// Reads `path` as a repository without searching parent folders. Returns
// false when the folder is not an openable repository, or when the probe is
// cancelled or reaches its deadline.
bool probeGitRepository(const QByteArray &path, const CancelToken &cancel,
                        GitInfo *info);

QJsonObject gitInfoToJsonObject(const GitInfo &info);
