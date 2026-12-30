#pragma once

// Shared internal includes for the deviceservice.cpp translation units.
// GDBus introspection calls a struct member `signals`, so GIO headers are
// included after Qt with the keyword macro undefined (matching the original
// deviceservice.cpp translation unit).

#include "deviceservice.h"
#include "deviceservice_internal.h"
#include "deviceservice_types.h"
#include "requestidentity.h"
#include "cupservice.h"
#include "diagnostics.h"
#include "operationsummary.h"
#include "operationprogress.h"
#include "archiveservice.h"
#include "fileentry.h"
#include <vb/mediainfo/mediainfo.h>
#include "thumbnails.h"
#include "udiskswatcher.h"
#include "mountinfo.h"
#include "mountpoint.h"

namespace mountpoint = vb::filemanager::mountpoint;

#include <QCoreApplication>
#include <QDBusArgument>
#include <QDBusConnection>
#include <QDBusError>
#include <QDBusMessage>
#include <QDBusMetaType>
#include <QDBusObjectPath>
#include <QDBusPendingCall>
#include <QDBusVariant>
#include <QDeadlineTimer>
#include <QDir>
#include <QElapsedTimer>
#include <QFile>
#include <QFileInfo>
#include <QHash>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonParseError>
#include <QLocale>
#include <QMimeDatabase>
#include <QMimeType>
#include <QRegularExpression>
#include <QSet>
#include <QSocketNotifier>
#include <QStandardPaths>
#include <QStorageInfo>
#include <QThread>
#include <QUrl>

#undef signals
#include <gio/gio.h>

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <condition_variable>
#include <fcntl.h>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <optional>
#include <thread>
#include <sys/stat.h>
#include <unistd.h>
