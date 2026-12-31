#pragma once

// DeviceService private implementation state shared by its compilation units.
// The state is owned by the scheduler's Devices lane; only stateless inventory
// queries run on the Inventory lane.

#include "deviceservice.h"
#include "deviceservice_internal.h"
#include "udiskswatcher.h"

#include <QHash>
#include <QJsonObject>
#include <QObject>
#include <QSocketNotifier>

#include <functional>
#include <fcntl.h>
#include <unistd.h>

struct DeviceService::Impl {
  struct HealthDetailCache {
    QString sample;
    QJsonObject detail;
  };
  EventSink events;
  vb::filemanager::deviceinternal::AdminSession admin;
  QObject monitorContext;
  GVolumeMonitor *monitor = nullptr;
  UDisksWatcher *udisks = nullptr;
  QSocketNotifier *mountInfoNotifier = nullptr;
  int mountInfoFd = -1;
  QHash<QString, HealthDetailCache> healthCache;

  void emitDevicesChanged() {
    if (events)
      events(QJsonObject{
          {QStringLiteral("event"), QStringLiteral("devicesChanged")}});
  }

  static void deviceChanged(gpointer data) {
    static_cast<Impl *>(data)->emitDevicesChanged();
  }

  explicit Impl(EventSink sink) : events(std::move(sink)) {
    admin.events = events;
    udisks = new UDisksWatcher(&monitorContext);
    QObject::connect(udisks, &UDisksWatcher::changed, &monitorContext,
                     [this] { emitDevicesChanged(); });
    mountInfoFd = ::open("/proc/self/mountinfo", O_RDONLY | O_CLOEXEC);
    if (mountInfoFd >= 0) {
      mountInfoNotifier =
          new QSocketNotifier(mountInfoFd, QSocketNotifier::Exception,
                              &monitorContext);
      QObject::connect(mountInfoNotifier, &QSocketNotifier::activated,
                       &monitorContext, [this] {
                         if (mountInfoFd >= 0)
                           ::lseek(mountInfoFd, 0, SEEK_SET);
                         emitDevicesChanged();
                       });
    }
  }

  GVolumeMonitor *volumeMonitor() {
    if (monitor != nullptr)
      return monitor;
    // GIO can activate several session services synchronously. Initialize
    // on the monitor's owning thread only when inventory needs GVfs.
    monitor = g_volume_monitor_get();
    g_signal_connect(monitor, "mount-added", G_CALLBACK(deviceChanged), this);
    g_signal_connect(monitor, "mount-changed", G_CALLBACK(deviceChanged), this);
    g_signal_connect(monitor, "mount-removed", G_CALLBACK(deviceChanged), this);
    g_signal_connect(monitor, "volume-added", G_CALLBACK(deviceChanged), this);
    g_signal_connect(monitor, "volume-changed", G_CALLBACK(deviceChanged), this);
    g_signal_connect(monitor, "volume-removed", G_CALLBACK(deviceChanged),
                     this);
    g_signal_connect(monitor, "drive-connected", G_CALLBACK(deviceChanged),
                     this);
    g_signal_connect(monitor, "drive-disconnected", G_CALLBACK(deviceChanged),
                     this);
    return monitor;
  }

  ~Impl() {
    if (monitor != nullptr) {
      g_signal_handlers_disconnect_by_data(monitor, this);
      g_object_unref(monitor);
    }
    if (mountInfoFd >= 0) {
      ::close(mountInfoFd);
      mountInfoFd = -1;
    }
  }
};
