#pragma once

#include <QByteArray>
#include <QString>
#include <functional>
#include <memory>

class StagedOutput;

// Hold the returned subscription for as long as an output is being written.
// An empty name exposes the immediate children of a staging directory. With
// a name, the source is either the open file itself or a child of the given fd.
using ObserveStagedOutput = std::function<std::shared_ptr<const StagedOutput>(
    const QByteArray &destination, int fd, const QString &name, const QByteArray &source)>;
