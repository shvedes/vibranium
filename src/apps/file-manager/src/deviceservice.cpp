#include "deviceservice.h"
#include "deviceservice_common.h"

using namespace vb::filemanager::deviceinternal;

static QJsonArray standardPlaces(const CancelToken &cancel) {
  QJsonArray places;
  QSet<QString> seen;

  const auto addPlace = [&](const QString &label, const QString &raw,
                            const QString &icon) {
    if (cancel.cancelled() || raw.isEmpty())
      return;
    const QString path = QDir::cleanPath(raw);
    if (path.isEmpty() || !path.startsWith(QLatin1Char('/')) ||
        seen.contains(path))
      return;
    if (!QFileInfo(path).isDir())
      return;
    seen.insert(path);
    places.append(QJsonObject{
        {QStringLiteral("label"), label},
        {QStringLiteral("path"), path},
        {QStringLiteral("icon"), icon},
    });
  };

  addPlace(QStringLiteral("Home"),
           QStandardPaths::writableLocation(QStandardPaths::HomeLocation),
           QStringLiteral("home"));
  addPlace(QStringLiteral("Desktop"),
           QStandardPaths::writableLocation(QStandardPaths::DesktopLocation),
           QStringLiteral("monitor"));
  addPlace(QStringLiteral("Documents"),
           QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation),
           QStringLiteral("file"));
  addPlace(QStringLiteral("Downloads"),
           QStandardPaths::writableLocation(QStandardPaths::DownloadLocation),
           QStringLiteral("download"));
  addPlace(QStringLiteral("Pictures"),
           QStandardPaths::writableLocation(QStandardPaths::PicturesLocation),
           QStringLiteral("image"));
  addPlace(QStringLiteral("Music"),
           QStandardPaths::writableLocation(QStandardPaths::MusicLocation),
           QStringLiteral("eighth-note"));
  addPlace(QStringLiteral("Videos"),
           QStandardPaths::writableLocation(QStandardPaths::MoviesLocation),
           QStringLiteral("clapperboard"));

  return places;
}

Reply DeviceService::locations(const CancelToken &cancel, const TrashProbe &trashHasEntries) {
  QJsonObject result{{QStringLiteral("places"), standardPlaces(cancel)}};
  if (trashHasEntries)
    result.insert(QStringLiteral("trashEmpty"), !trashHasEntries());
  return Reply::ok(result);
}

Reply DeviceService::networks(const CancelToken &cancel) {
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The network inventory was cancelled"));
  const NetworkSnapshot snapshot = onMonitorThread(
      [this] { return networkSnapshot(_impl->volumeMonitor()); },
      &_impl->monitorContext);
  QJsonArray schemes;
  for (const QString &scheme : snapshot.schemes)
    schemes.append(scheme);
  return Reply::ok(QJsonObject{
      {QStringLiteral("available"), snapshot.available},
      {QStringLiteral("schemes"), schemes},
      {QStringLiteral("connected"), snapshot.connected},
      {QStringLiteral("discovered"), snapshot.discovered},
  });
}

Reply DeviceService::diagnostics(const CancelToken &cancel)
{
  QStringList schemes;
  bool available = false;
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The diagnostics read was cancelled"));
  const NetworkSnapshot snapshot = onMonitorThread(
      [this] { return networkSnapshot(_impl->volumeMonitor()); },
      &_impl->monitorContext);
  available = snapshot.available;
  schemes = snapshot.schemes;

  // "degraded" is the third state: something answered, but not with the
  // backends this build expects. A GVfs with only MTP or AFC loaded has a
  // working daemon but no conventional network transport.
  const bool transport = schemes.contains(QStringLiteral("sftp"))
      || schemes.contains(QStringLiteral("smb"))
      || schemes.contains(QStringLiteral("ftp"))
      || schemes.contains(QStringLiteral("dav"))
      || schemes.contains(QStringLiteral("davs"))
      || schemes.contains(QStringLiteral("webdav"))
      || schemes.contains(QStringLiteral("nfs"))
      || schemes.contains(QStringLiteral("afp"));

  const auto check = [](const QString &id, const QString &category,
                        const QString &description, bool optional) {
      Diagnostics::Check row;
      row.id = id;
      row.category = category;
      row.description = description;
      row.optional = optional;
      return row;
  };

  Diagnostics::Check gvfs = check(QStringLiteral("gvfs"), QStringLiteral("filesystem"),
                                  QStringLiteral("Remote filesystems"), false);
  if (!available) {
      gvfs.version = QString();
      gvfs.state = QStringLiteral("missing");
      gvfs.cause = QStringLiteral("missing-dependency");
      gvfs.message = QStringLiteral("Remote filesystem support is unavailable.");
      gvfs.details = {QStringLiteral("The GVfs volume monitor did not answer.")};
      gvfs.impact = QStringLiteral(
          "SFTP, SMB, NFS and other remote locations cannot be opened.");
      gvfs.resolution = QStringLiteral("Install gvfs and restart the session.");
  } else if (transport) {
      gvfs.state = QStringLiteral("healthy");
      gvfs.message = QStringLiteral("Remote filesystem support available.");
      gvfs.details = {QStringLiteral("Protocols: %1").arg(schemes.join(QStringLiteral(", ")))};
  } else {
      gvfs.state = QStringLiteral("degraded");
      gvfs.cause = QStringLiteral("partial");
      gvfs.message = QStringLiteral("GVfs is running without a network transport.");
      gvfs.details = {schemes.isEmpty()
              ? QStringLiteral("No GVfs schemes were reported.")
              : QStringLiteral("Protocols: %1").arg(schemes.join(QStringLiteral(", ")))};
      gvfs.impact = QStringLiteral(
          "Network locations cannot be opened; portable devices may still work.");
      gvfs.resolution = QStringLiteral(
          "Install the GVfs backend for the protocols you need (gvfs-smb, gvfs-nfs, gvfs-afc).");
  }

  const bool mtp = schemes.contains(QStringLiteral("mtp"));
  Diagnostics::Check mtpRow = check(QStringLiteral("gvfs-mtp"), QStringLiteral("filesystem"),
                                    QStringLiteral("MTP and PTP · Portable devices"), true);
  if (!available) {
      mtpRow.state = QStringLiteral("blocked");
      mtpRow.cause = QStringLiteral("dependency");
      mtpRow.message = QStringLiteral("MTP support was not checked because GVfs is unavailable.");
      mtpRow.details = {QStringLiteral("Requires gvfs.")};
      mtpRow.impact = QStringLiteral("Portable devices cannot be browsed.");
      mtpRow.resolution = QStringLiteral("Install gvfs and restart the session.");
  } else if (mtp) {
      mtpRow.state = QStringLiteral("healthy");
      mtpRow.message = QStringLiteral("Portable device backend available.");
      mtpRow.details = {QStringLiteral("MTP and PTP devices can be browsed.")};
  } else {
      mtpRow.state = QStringLiteral("missing");
      mtpRow.cause = QStringLiteral("missing-dependency");
      mtpRow.message = QStringLiteral("The MTP backend is not loaded.");
      mtpRow.details = {QStringLiteral(
          "The gvfs-mtp package is missing or its daemon did not start.")};
      mtpRow.impact = QStringLiteral("Android phones and PTP cameras do not appear in Devices.");
      mtpRow.resolution = QStringLiteral("Install gvfs-mtp and reconnect the device.");
  }

  Diagnostics::Check glib = check(QStringLiteral("glib"), QStringLiteral("filesystem"),
                                  QStringLiteral("Desktop integration"), false);
  glib.state = QStringLiteral("healthy");
  glib.version = QStringLiteral("%1.%2.%3")
                     .arg(glib_major_version)
                     .arg(glib_minor_version)
                     .arg(glib_micro_version);
  glib.message = QStringLiteral("Desktop entries and application launching available.");
  glib.details = {QStringLiteral("The Open with menu and application picker use GIO.")};

  const bool images = ThumbnailService::available(false, cancel);
  const bool videos = ThumbnailService::available(true, cancel);

  Diagnostics::Check mediaInfo = check(QStringLiteral("mediainfo"), QStringLiteral("media"),
                                       QStringLiteral("Audio and video metadata"), true);
  if (vb::mediainfo::available()) {
      mediaInfo.state = QStringLiteral("healthy");
      mediaInfo.message = QStringLiteral("MediaInfoLib loaded successfully.");
      mediaInfo.details = {QStringLiteral("Audio and video metadata is read in-process.")};
  } else {
      mediaInfo.state = QStringLiteral("missing");
      mediaInfo.cause = QStringLiteral("missing-dependency");
      mediaInfo.message = QStringLiteral("MediaInfoLib is unavailable.");
      mediaInfo.details = {QStringLiteral("The File Manager was built without MediaInfoLib.")};
      mediaInfo.impact = QStringLiteral("Audio and video details are omitted from the preview.");
      mediaInfo.resolution = QStringLiteral("Install libmediainfo and rebuild the File Manager.");
  }

  Diagnostics::Check vips = check(QStringLiteral("libvips"), QStringLiteral("media"),
                                  QStringLiteral("Image thumbnails"), true);
  if (images) {
      vips.state = QStringLiteral("healthy");
      vips.message = QStringLiteral("Image thumbnail backend available.");
      vips.details = {QStringLiteral("Image previews and thumbnails are decoded in-process.")};
  } else {
      vips.state = QStringLiteral("missing");
      vips.cause = QStringLiteral("missing-dependency");
      vips.message = QStringLiteral("The image thumbnail backend is unavailable.");
      vips.details = {QStringLiteral("This build was made without libvips.")};
      vips.impact = QStringLiteral("Images show generic icons instead of thumbnails.");
      vips.resolution = QStringLiteral("Install libvips.");
  }

  Diagnostics::Check mediaThumbs = check(QStringLiteral("libffmpegthumbnailer"),
                                         QStringLiteral("media"),
                                         QStringLiteral("Video thumbnails and audio cover art"), true);
  if (videos) {
      mediaThumbs.state = QStringLiteral("healthy");
      mediaThumbs.message = QStringLiteral("Media thumbnail backend available.");
      mediaThumbs.details = {QStringLiteral(
          "Video thumbnails and audio cover art are decoded in-process.")};
  } else {
      mediaThumbs.state = QStringLiteral("missing");
      mediaThumbs.cause = QStringLiteral("missing-dependency");
      mediaThumbs.message = QStringLiteral("The media thumbnail backend is unavailable.");
      mediaThumbs.details = {QStringLiteral("This build was made without libffmpegthumbnailer.")};
      mediaThumbs.impact = QStringLiteral(
          "Videos show generic icons and audio cover art is unavailable.");
      mediaThumbs.resolution = QStringLiteral("Install ffmpegthumbnailer.");
  }

  QJsonArray checks{
      gvfs.json(),      mtpRow.json(),    glib.json(),      mediaInfo.json(),
      vips.json(),      mediaThumbs.json(), ArchiveService::diagnostic(),
      ArchiveService::xzDiagnostic(), ArchiveService::zipDiagnostic(),
  };
  // Printing is an optional runtime capability. These rows distinguish a
  // missing client library, an unreachable server and a queue set with no
  // default printer; the application remains usable without any of them.
  const QJsonArray cupsRows = CupsService::diagnostic();
  for (const QJsonValue &entry : cupsRows)
      checks.append(entry);

  // Groups are defined here, beside the checks that carry their category, so
  // the card never hardcodes a section. A group with no rows is still
  // returned: that is what the summary counts say.
  const auto group = [&checks](const QString &id, const QString &title) {
      QJsonArray members;
      for (const QJsonValue &entry : checks) {
          if (entry.toObject().value(QStringLiteral("category")).toString() == id)
              members.append(entry);
      }
      return QJsonObject{{QStringLiteral("id"), id},
                         {QStringLiteral("title"), title},
                         {QStringLiteral("checks"), members}};
  };
  const QJsonArray groups{
      group(QStringLiteral("printing"), QStringLiteral("Printing")),
      group(QStringLiteral("filesystem"), QStringLiteral("Filesystem & Devices")),
      group(QStringLiteral("media"), QStringLiteral("Media")),
      group(QStringLiteral("archives"), QStringLiteral("Archives")),
  };

  QJsonObject counts{{QStringLiteral("healthy"), 0},
                     {QStringLiteral("degraded"), 0},
                     {QStringLiteral("missing"), 0},
                     {QStringLiteral("blocked"), 0}};
  int requiredFailures = 0;
  int optionalFailures = 0;
  for (const QJsonValue &entry : checks) {
      const QJsonObject row = entry.toObject();
      const QString state = row.value(QStringLiteral("state")).toString();
      counts[state] = counts.value(state).toInt() + 1;
      if (state == QLatin1String("healthy"))
          continue;
      if (row.value(QStringLiteral("optional")).toBool())
          ++optionalFailures;
      else
          ++requiredFailures;
  }
  // Required capabilities decide whether the application itself is degraded;
  // an unavailable optional feature only makes it partially operational. The
  // frontend renders this summary, it never recomputes it.
  const QString overall = requiredFailures > 0 ? QStringLiteral("degraded")
      : optionalFailures > 0 ? QStringLiteral("partial")
                             : QStringLiteral("healthy");

  return Reply::ok(QJsonObject{
      {QStringLiteral("daemons"), checks},
      {QStringLiteral("groups"), groups},
      {QStringLiteral("summary"),
       QJsonObject{{QStringLiteral("state"), overall},
                   {QStringLiteral("total"), int(checks.size())},
                   {QStringLiteral("counts"), counts},
                   {QStringLiteral("requiredFailures"), requiredFailures},
                   {QStringLiteral("optionalFailures"), optionalFailures}}},
  });
}

Reply DeviceService::places(const CancelToken &cancel, const TrashProbe &trashHasEntries)
{
  QJsonArray devices;

  // One UDisks2 inventory feeds both sections, so mounting does not
  // reclassify a USB volume as a fixed disk.
  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  QHash<QString, BlockInfo> blockInfo;
  const QJsonArray unmounted =
      unmountedDevices(cancel, &blockInfo, snapshot);

  // Root is a real device row, not a synthetic place. It carries the same
  // free/total usage as every other mounted volume and stays first. Its
  // visible name is the filesystem/partition label, never the old hardcoded
  // "System" placeholder.
  const QStorageInfo systemStorage(QStringLiteral("/"));
  if (systemStorage.isValid() && systemStorage.isReady()) {
    const QString devicePath = QString::fromLocal8Bit(systemStorage.device());
    const BlockInfo rootInfo = blockInfo.value(canonicalBlockPath(devicePath));
    const QString rootLabel = !rootInfo.label.isEmpty()
                                  ? rootInfo.label
                                  : QStringLiteral("File System");
    devices.append(QJsonObject{
        {QStringLiteral("label"), rootLabel},
        {QStringLiteral("path"), QStringLiteral("/")},
        {QStringLiteral("mountPath"), QStringLiteral("/")},
        {QStringLiteral("icon"), QStringLiteral("hard-drive")},
        {QStringLiteral("device"),
         devicePath.isEmpty() ? QStringLiteral("system:/") : devicePath},
        {QStringLiteral("id"), QStringLiteral("system:/")},
        {QStringLiteral("fstype"),
         QString::fromLatin1(systemStorage.fileSystemType())},
        {QStringLiteral("mounted"), true},
        {QStringLiteral("removable"), false},
        {QStringLiteral("system"), true},
        {QStringLiteral("freeBytes"), double(systemStorage.bytesAvailable())},
        {QStringLiteral("totalBytes"), double(systemStorage.bytesTotal())},
        {QStringLiteral("sizeBytes"), double(systemStorage.bytesTotal())},
    });
  }

  QSet<QString> mountedDevices;
  QSet<QString> mountedPaths;
  // Read mount names before probing capacity. QStorageInfo::mountedVolumes
  // calls statfs on every mount, so an unavailable kernel share can hold
  // inventory and shutdown inside the kernel.
  const QVector<MountEntry> mounts = mountEntries();
  const auto appendMounted = [&](const QString &mount, const QString &devicePath,
                                 const QString &fsType, bool network,
                                 const QStorageInfo &storage) {
    if (mount.isEmpty() || mountedPaths.contains(mount))
      return;
    mountedPaths.insert(mount);
    const QString blockKey = canonicalBlockPath(devicePath);
    const bool knownBlock = blockInfo.contains(blockKey);
    const BlockInfo info = blockInfo.value(blockKey);
    QString label = info.label;
    if (label.isEmpty() && !network)
      label = storage.displayName().trimmed();
    if (label.isEmpty())
      label = QFileInfo(mount).fileName().replace(QLatin1Char('_'),
                                                  QLatin1Char(' '));
    if (label.isEmpty())
      label = devicePath;
    if (!devicePath.isEmpty())
      mountedDevices.insert(blockKey);
    QJsonObject device;
    device.insert(QStringLiteral("label"), label);
    device.insert(QStringLiteral("path"), mount);
    device.insert(QStringLiteral("mountPath"), mount);
    device.insert(QStringLiteral("icon"), QStringLiteral("hard-drive"));
    device.insert(QStringLiteral("device"), devicePath);
    device.insert(QStringLiteral("id"),
                  knownBlock && !info.uuid.isEmpty()       ? info.uuid
                  : knownBlock && !info.partUuid.isEmpty() ? info.partUuid
                  : !blockKey.isEmpty()                    ? blockKey
                                                           : devicePath);
    device.insert(QStringLiteral("fstype"), fsType);
    device.insert(QStringLiteral("mounted"), true);
    // The block device itself is the only authority. An internal SATA or
    // NVMe volume can be mounted under /run/media by a user or a helper; a
    // path under that directory is not evidence that the disk is
    // removable, and treating it as such moved fixed disks into Removable
    // media as soon as they were mounted.
    device.insert(QStringLiteral("removable"),
                  knownBlock ? info.removable
                             : removableBlockDevice(devicePath));
    device.insert(QStringLiteral("freeBytes"),
                  network ? -1.0 : double(storage.bytesAvailable()));
    device.insert(QStringLiteral("totalBytes"), network ? -1.0 : double(storage.bytesTotal()));
    device.insert(QStringLiteral("sizeBytes"), network ? -1.0 : double(storage.bytesTotal()));
    devices.append(device);
  };
  for (const MountEntry &entry : mounts) {
    if (cancel.cancelled())
      break;
    const QString mount = QDir::cleanPath(entry.mountPoint);
    const QByteArray type = entry.fsType.toLatin1();
    if (mount.isEmpty() || systemMount(mount, type))
      continue;
    const bool network = networkFilesystem(type);
    const QStorageInfo storage = network ? QStorageInfo() : QStorageInfo(mount);
    if (!network && (!storage.isValid() || !storage.isReady() || storage.rootPath() != mount))
      continue;
    appendMounted(mount, entry.source, entry.fsType, network, storage);
  }
  // UDisks2 reports mounts the kernel table may not expose to this process
  // (for example a fake service or a namespaced mount). Show the same rows.
  for (const UDisksBlockInfo &block : snapshot.blocks) {
    if (cancel.cancelled())
      break;
    for (const QString &mountPoint : block.mountPoints) {
      if (!mountPoint.startsWith(QLatin1Char('/')))
        continue;
      const QString mount = QDir::cleanPath(mountPoint);
      if (mount.isEmpty() || systemMount(mount, block.idType.toLatin1()))
        continue;
      const QStorageInfo storage(mount);
      appendMounted(mount, block.device, block.idType, false, storage);
    }
  }

  for (const QJsonValue &value : unmounted) {
    const QJsonObject device = value.toObject();
    const QString path = device.value(QStringLiteral("device")).toString();
    if (path.isEmpty() || mountedDevices.contains(canonicalBlockPath(path)))
      continue;
    devices.append(device);
  }

  QSet<QString> gvfsUris;
  QJsonArray gvfs;
  if (!cancel.cancelled()) {
    gvfs = onMonitorThread(
        [this] { return volumeSnapshot(_impl->volumeMonitor()); },
        &_impl->monitorContext);
  }
  for (const QJsonValue &value : gvfsDevices(std::move(gvfs), cancel)) {
    const QJsonObject device = value.toObject();
    const QString uri = device.value(QStringLiteral("device")).toString();
    if (uri.isEmpty() || gvfsUris.contains(uri))
      continue;
    gvfsUris.insert(uri);
    devices.append(device);
  }

  QJsonObject result{
      {QStringLiteral("places"), standardPlaces(cancel)},
      {QStringLiteral("devices"), devices},
  };
  if (trashHasEntries)
    result.insert(QStringLiteral("trashEmpty"), !trashHasEntries());
  return Reply::ok(result);
}

// The drive Properties popup is fed from UDisks2 block/drive properties,
// sysfs hardware facts and QStorageInfo for live usage.
Reply DeviceService::deviceInfo(const QJsonObject &request,
                                const CancelToken &cancel) {
  const QString requested =
      request.value(QStringLiteral("device")).toString().trimmed();
  const QString mountHint =
      request.value(QStringLiteral("path")).toString().trimmed();
  if (requested.isEmpty() && mountHint.isEmpty())
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A drive is required"));

  QJsonArray lines;
  // Rows with an empty value are left out.
  const auto add = [&lines](const QString &label, const QString &value) {
    const QString text = value.trimmed();
    if (!text.isEmpty())
      lines.append(QJsonObject{{"label", label}, {"value", text}});
  };
  const auto yesNo = [](bool value) {
    return value ? QStringLiteral("Yes") : QStringLiteral("No");
  };
  const auto bytesText = [](qint64 bytes) {
    return QLocale().formattedDataSize(bytes, 2,
                                       QLocale::DataSizeTraditionalFormat);
  };
  const auto readSys = [](const QString &path) {
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly))
      return QString();
    return QString::fromUtf8(file.readAll()).trimmed();
  };

  QString title = QFileInfo(mountHint).fileName();
  QString mountPath = mountHint;
  ResolvedHealthTarget healthTarget;
  healthTarget.state = QStringLiteral("unsupported");
  healthTarget.reason = QStringLiteral("SMART health is only available for local drives.");

  if (requested.contains(QStringLiteral("://"))) {
    add(QStringLiteral("Type"), QStringLiteral("Portable or network volume"));
    add(QStringLiteral("Address"), requested);
    add(QStringLiteral("Mounted at"), mountPath);
  } else {
    const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
    healthTarget = healthTargetForReference(snapshot, requested);
    if (healthTarget.state == QLatin1String("unavailable") &&
        snapshot.blocks.isEmpty() && snapshot.drives.isEmpty() &&
        !QDBusConnection::systemBus().isConnected()) {
      healthTarget.reason =
          QStringLiteral("UDisks2 is not available on the system bus.");
    }
    const int index = findBlockIndex(snapshot, requested);
    const UDisksBlockInfo block =
        index >= 0 ? snapshot.blocks.at(index) : UDisksBlockInfo{};
    const UDisksDriveInfo drive = snapshot.drives.value(block.drivePath);
    const QString nodePath = block.device.isEmpty()
                                 ? canonicalBlockPath(requested)
                                 : block.device;
    const QString name = QFileInfo(nodePath).fileName();
    if (name.isEmpty())
      return Reply::fail(QStringLiteral("invalid-argument"),
                         QStringLiteral("A drive is required"));
    const QString sys = QStringLiteral("/sys/class/block/") + name;

    QString label = block.label;
    if (label.isEmpty())
      label = block.partLabel;
    title = !label.isEmpty() ? label : nodePath;
    QString type;
    if (block.hasPartition)
      type = QStringLiteral("Partition");
    else if (block.hasEncrypted ||
             block.idType == QLatin1String("crypto_LUKS") ||
             (block.drivePath.isEmpty() &&
              nodePath.startsWith(QLatin1String("/dev/dm-"))))
      type = QStringLiteral("Encrypted volume");
    else if (block.hasFilesystem)
      type = QStringLiteral("Disk");
    add(QStringLiteral("Type"), type);
    add(QStringLiteral("Device"), nodePath);
    if (!drive.vendor.isEmpty() || !drive.model.isEmpty())
      add(QStringLiteral("Model"),
          (drive.vendor + QLatin1Char(' ') + drive.model).trimmed());
    add(QStringLiteral("Serial"), drive.serial);
    add(QStringLiteral("Revision"), drive.revision);
    add(QStringLiteral("Connection"), drive.connectionBus);
    const QString state = !drive.state.isEmpty()
                              ? drive.state
                              : readSys(sys + QStringLiteral("/device/state"));
    add(QStringLiteral("State"), state);
    const bool removable = block.removable || drive.removable ||
                           drive.mediaRemovable || drive.hotplug ||
                           readSys(sys + QStringLiteral("/removable")) == QLatin1String("1");
    add(QStringLiteral("Removable"), yesNo(removable));
    add(QStringLiteral("Hot-pluggable"),
        yesNo(block.hotplug || drive.hotplug));
    add(QStringLiteral("Rotational"), yesNo(drive.rotational));
    add(QStringLiteral("Read-only"),
        yesNo(block.readOnly || drive.readOnly ||
              readSys(sys + QStringLiteral("/ro")) == QLatin1String("1")));
    // sysfs always counts 512-byte sectors, whatever the drive uses.
    double sizeBytes = block.size;
    if (sizeBytes <= 0) {
      const qint64 sectors =
          readSys(sys + QStringLiteral("/size")).toLongLong();
      if (sectors > 0)
        sizeBytes = double(sectors) * 512.0;
    }
    if (sizeBytes > 0)
      add(QStringLiteral("Size"), bytesText(qint64(sizeBytes)));
    add(QStringLiteral("Filesystem"), block.idType);
    add(QStringLiteral("Label"), block.label);
    add(QStringLiteral("Partition label"), block.partLabel);
    add(QStringLiteral("UUID"), block.uuid);
    add(QStringLiteral("Partition UUID"), block.partUuid);
    const int logical = readSys(sys + QStringLiteral("/queue/logical_block_size")).toInt();
    const int physical = readSys(sys + QStringLiteral("/queue/physical_block_size")).toInt();
    if (logical > 0)
      add(QStringLiteral("Logical sector"), QString::number(logical) + " B");
    if (physical > 0)
      add(QStringLiteral("Physical sector"), QString::number(physical) + " B");
    for (const QString &candidate : block.mountPoints) {
      if (candidate.startsWith(QLatin1Char('/'))) {
        mountPath = candidate;
        break;
      }
    }
    if (mountPath.isEmpty())
      mountPath = mountPointForDevice(nodePath);
    add(QStringLiteral("Mounted at"), mountPath);
    add(QStringLiteral("Sysfs"), sys);
  }

  // Live usage comes from the mount itself, and mount options come from the
  // parsed mount table.
  const QStorageInfo storage(mountPath);
  if (!mountPath.isEmpty() && storage.isValid() && storage.isReady()) {
    add(QStringLiteral("Total size"), bytesText(storage.bytesTotal()));
    add(QStringLiteral("Free space"), bytesText(storage.bytesAvailable()));
  }
  if (!mountPath.isEmpty())
    add(QStringLiteral("Mount options"), mountOptionsForPath(mountPath));

  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The drive probe was cancelled"));
  return Reply::ok(QJsonObject{
      {QStringLiteral("title"), title.isEmpty() ? requested : title},
      {QStringLiteral("device"), requested},
      {QStringLiteral("lines"), lines},
      {QStringLiteral("health"), healthTargetJson(healthTarget)},
  });
}

Reply DeviceService::deviceHealth(const QJsonObject &request,
                                 const CancelToken &cancel) {
  HealthContext context;
  QString errorCode;
  QString errorMessage;
  if (!resolveHealthContext(request, cancel, &context, &errorCode, &errorMessage))
    return Reply::fail(errorCode, errorMessage);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The SMART health request was cancelled"));
  QJsonObject result = readHealthOverview(context, cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The SMART health request was cancelled"));
  const QString state = result.value(QStringLiteral("state")).toString();
  if (state == QLatin1String("unavailable")) {
    _impl->healthCache.remove(context.drive);
  } else if (state == QLatin1String("ok")) {
    const QString sample = result.value(QStringLiteral("sampleUpdated")).toString();
    auto it = _impl->healthCache.find(context.drive);
    if (it != _impl->healthCache.end()) {
      if (it->sample == sample)
        mergeHealthDetail(&result, it->detail);
      else
        _impl->healthCache.erase(it);
    }
  }
  return Reply::ok(result);
}

Reply DeviceService::deviceHealthAttributes(const QJsonObject &request,
                                            const CancelToken &cancel) {
  HealthContext context;
  QString errorCode;
  QString errorMessage;
  if (!resolveHealthContext(request, cancel, &context, &errorCode, &errorMessage))
    return Reply::fail(errorCode, errorMessage);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The SMART attribute request was cancelled"));
  QJsonObject detail = readHealthOverview(context, cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The SMART attribute request was cancelled"));
  if (detail.value(QStringLiteral("state")).toString() != QLatin1String("ok")) {
    if (detail.value(QStringLiteral("state")).toString() == QLatin1String("unavailable"))
      _impl->healthCache.remove(context.drive);
    return Reply::ok(detail);
  }
  const QString sample = detail.value(QStringLiteral("sampleUpdated")).toString();

  if (context.family == QLatin1String("ata")) {
    QVariantMap options;
    // Do not spin up a sleeping disk only to show its attributes.
    options.insert(QStringLiteral("nowakeup"), true);
    const UDisksReply reply = callUDisks(
        context.drive, QString::fromLatin1(kUDisksAtaInterface),
        QStringLiteral("SmartGetAttributes"),
        QVariantList{QVariant::fromValue(options)}, cancel, 10000);
    if (cancel.cancelled() || reply.cancelled)
      return Reply::fail(QStringLiteral("cancelled"),
                         QStringLiteral("The SMART attribute request was cancelled"));
    if (!reply.ok) {
      QJsonObject failure = healthErrorResult(
          context, reply, QStringLiteral("Could not read SMART attributes."));
      if (failure.value(QStringLiteral("state")).toString() ==
          QLatin1String("unavailable"))
        _impl->healthCache.remove(context.drive);
      return Reply::ok(failure);
    }
    int failingCount = 0;
    int reportedCount = 0;
    const QVariant attributeValue = reply.arguments.isEmpty()
                                        ? QVariant()
                                        : reply.arguments.at(0);
    detail.insert(QStringLiteral("attributes"),
                  parseAtaAttributes(attributeValue, &failingCount, &reportedCount));
    detail.insert(QStringLiteral("failingAttributeCount"),
                  QString::number(failingCount));

    // The attribute table can disagree with the summary properties. The worse
    // of the two decides the status.
    const qlonglong propertyFailing =
        detail.value(QStringLiteral("failingAttributes")).toString().toLongLong();
    const qlonglong badSectors =
        detail.value(QStringLiteral("badSectors")).toString().toLongLong();
    const qlonglong failedPast =
        detail.value(QStringLiteral("failingAttributesInPast")).toString().toLongLong();
    QString status = detail.value(QStringLiteral("status")).toString();
    QString statusText = detail.value(QStringLiteral("statusText")).toString();
    QString message = detail.value(QStringLiteral("message")).toString();
    if (sample.isEmpty()) {
      status = QStringLiteral("unknown");
      statusText = QStringLiteral("Unknown");
      message = QStringLiteral("SMART data has not been sampled yet.");
    } else if (status == QLatin1String("failing") || propertyFailing > 0 ||
               failingCount > 0) {
      status = QStringLiteral("failing");
      statusText = QStringLiteral("Failing");
      message = QStringLiteral("SMART reports failing attributes.");
    } else if (badSectors > 0 || failedPast > 0) {
      status = QStringLiteral("warning");
      statusText = QStringLiteral("Warning");
      message = QStringLiteral("SMART reports bad sectors or past attribute failures.");
    } else {
      status = QStringLiteral("healthy");
      statusText = QStringLiteral("Healthy");
      message = QStringLiteral("Drive health is good.");
    }
    detail.insert(QStringLiteral("status"), status);
    detail.insert(QStringLiteral("statusText"), statusText);
    detail.insert(QStringLiteral("message"), message);
  } else {
    const UDisksReply reply = callUDisks(
        context.drive, QString::fromLatin1(kUDisksNvmeInterface),
        QStringLiteral("SmartGetAttributes"),
        QVariantList{QVariant::fromValue(QVariantMap{})}, cancel, 10000);
    if (cancel.cancelled() || reply.cancelled)
      return Reply::fail(QStringLiteral("cancelled"),
                         QStringLiteral("The SMART attribute request was cancelled"));
    if (!reply.ok) {
      QJsonObject failure = healthErrorResult(
          context, reply, QStringLiteral("Could not read SMART attributes."));
      if (failure.value(QStringLiteral("state")).toString() ==
          QLatin1String("unavailable"))
        _impl->healthCache.remove(context.drive);
      return Reply::ok(failure);
    }
    const QVariantMap attrs = reply.arguments.isEmpty()
                                  ? QVariantMap()
                                  : parsePropertyMap(reply.arguments.at(0));
    const NvmeAttributeDetails parsed = parseNvmeAttributes(attrs);
    detail.insert(QStringLiteral("attributes"), parsed.attributes);
    if (parsed.percentUsed)
      detail.insert(QStringLiteral("wearUsed"),
                    QString::number(*parsed.percentUsed) + QStringLiteral("%"));
    if (parsed.availableSpare)
      detail.insert(QStringLiteral("availableSpare"),
                    QString::number(*parsed.availableSpare) + QStringLiteral("%"));
    if (parsed.availableSpareThreshold)
      detail.insert(QStringLiteral("availableSpareThreshold"),
                    QString::number(*parsed.availableSpareThreshold) +
                        QStringLiteral("%"));
    if (parsed.mediaErrors)
      detail.insert(QStringLiteral("mediaErrors"),
                    QString::number(*parsed.mediaErrors));

    QString status = detail.value(QStringLiteral("status")).toString();
    QString statusText = detail.value(QStringLiteral("statusText")).toString();
    QString message = detail.value(QStringLiteral("message")).toString();
    const QJsonValue warnings = detail.value(QStringLiteral("criticalWarnings"));
    if (sample.isEmpty()) {
      status = QStringLiteral("unknown");
      statusText = QStringLiteral("Unknown");
      message = QStringLiteral("SMART data has not been sampled yet.");
    } else if (warnings.isArray() && !warnings.toArray().isEmpty()) {
      status = QStringLiteral("failing");
      statusText = QStringLiteral("Failing");
      message = QStringLiteral("SMART reports critical warnings.");
    } else if (parsed.availableSpare && parsed.availableSpareThreshold &&
               *parsed.availableSpare < *parsed.availableSpareThreshold) {
      status = QStringLiteral("warning");
      statusText = QStringLiteral("Warning");
      message = QStringLiteral("Available spare is below its threshold.");
    } else if (parsed.mediaErrors && *parsed.mediaErrors > 0) {
      status = QStringLiteral("warning");
      statusText = QStringLiteral("Warning");
      message = QStringLiteral("SMART reports media errors.");
    } else {
      status = QStringLiteral("healthy");
      statusText = QStringLiteral("Healthy");
      message = QStringLiteral("Drive health is good.");
    }
    detail.insert(QStringLiteral("status"), status);
    detail.insert(QStringLiteral("statusText"), statusText);
    detail.insert(QStringLiteral("message"), message);
  }

  detail.insert(QStringLiteral("metrics"), healthMetrics(detail));
  // Keep a bounded cache of details for the last sample of each drive.
  DeviceService::Impl::HealthDetailCache cacheEntry;
  cacheEntry.sample = sample;
  cacheEntry.detail = detail;
  _impl->healthCache.insert(context.drive, cacheEntry);
  if (_impl->healthCache.size() > 32)
    _impl->healthCache.erase(_impl->healthCache.begin());
  return Reply::ok(detail);
}

Reply DeviceService::deviceHealthRefresh(const QJsonObject &request,
                                         const CancelToken &cancel) {
  HealthContext context;
  QString errorCode;
  QString errorMessage;
  if (!resolveHealthContext(request, cancel, &context, &errorCode, &errorMessage))
    return Reply::fail(errorCode, errorMessage);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The SMART refresh request was cancelled"));
  if (context.state != QLatin1String("ready")) {
    QJsonObject result = healthBaseResult(context, context.state,
                                          context.reason.isEmpty()
                                              ? QStringLiteral("SMART is not supported for this drive.")
                                              : context.reason);
    result.insert(QStringLiteral("message"), result.value(QStringLiteral("reason")));
    return Reply::ok(result);
  }
  if (context.family != QLatin1String("ata") &&
      context.family != QLatin1String("nvme")) {
    QJsonObject result = readHealthOverview(context, cancel);
    if (cancel.cancelled())
      return Reply::fail(QStringLiteral("cancelled"),
                         QStringLiteral("The SMART refresh request was cancelled"));
    return Reply::ok(result);
  }
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), true);
  if (context.family == QLatin1String("ata"))
    options.insert(QStringLiteral("nowakeup"), true);
  const QString interfaceName = context.family == QLatin1String("ata")
                                    ? QString::fromLatin1(kUDisksAtaInterface)
                                    : QString::fromLatin1(kUDisksNvmeInterface);
  const UDisksReply reply = callUDisks(
      context.drive, interfaceName, QStringLiteral("SmartUpdate"),
      QVariantList{QVariant::fromValue(options)}, cancel, 15000);
  if (cancel.cancelled() || reply.cancelled)
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The SMART refresh request was cancelled"));
  if (!reply.ok)
    return Reply::ok(healthErrorResult(
        context, reply, QStringLiteral("Could not update SMART data.")));
  QJsonObject result = readHealthOverview(context, cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The SMART refresh request was cancelled"));
  const QString state = result.value(QStringLiteral("state")).toString();
  if (state == QLatin1String("ok")) {
    const QString sample = result.value(QStringLiteral("sampleUpdated")).toString();
    auto it = _impl->healthCache.find(context.drive);
    if (it != _impl->healthCache.end()) {
      if (it->sample == sample)
        mergeHealthDetail(&result, it->detail);
      else
        _impl->healthCache.erase(it);
    }
  } else if (state == QLatin1String("unavailable")) {
    _impl->healthCache.remove(context.drive);
  }
  result.insert(QStringLiteral("refreshed"), true);
  return Reply::ok(result);
}

Reply DeviceService::deviceHealthSample(const QJsonObject &request,
                                        const CancelToken &cancel) {
  HealthContext context;
  QString errorCode;
  QString errorMessage;
  if (!resolveHealthContext(request, cancel, &context, &errorCode, &errorMessage))
    return Reply::fail(errorCode, errorMessage);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The NVMe sample request was cancelled"));
  if (context.family != QLatin1String("nvme")) {
    if (context.family == QLatin1String("ata")) {
      QJsonObject result = healthBaseResult(
          context, QStringLiteral("unsupported"),
          QStringLiteral("One-second hardware sampling is only available for NVMe drives."));
      return Reply::ok(result);
    }
    QJsonObject result = readHealthOverview(context, cancel);
    if (cancel.cancelled())
      return Reply::fail(QStringLiteral("cancelled"),
                         QStringLiteral("The NVMe sample request was cancelled"));
    return Reply::ok(result);
  }
  if (context.state != QLatin1String("ready")) {
    QJsonObject result = healthBaseResult(context, context.state, context.reason);
    return Reply::ok(result);
  }
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), true);
  const UDisksReply reply = callUDisks(
      context.drive, QString::fromLatin1(kUDisksNvmeInterface),
      QStringLiteral("SmartUpdate"),
      QVariantList{QVariant::fromValue(options)}, cancel, 10000);
  if (cancel.cancelled() || reply.cancelled)
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The NVMe sample request was cancelled"));
  if (!reply.ok) {
    QJsonObject result = healthErrorResult(
        context, reply, QStringLiteral("Could not sample NVMe SMART data."));
    if (result.value(QStringLiteral("state")).toString() ==
        QLatin1String("permission-denied")) {
      const QString reason = QStringLiteral(
          "NVMe hardware sampling was denied or requires interactive authorization.");
      result.insert(QStringLiteral("reason"), reason);
      result.insert(QStringLiteral("message"), reason);
      result.insert(QStringLiteral("samplingDenied"), true);
    }
    if (result.value(QStringLiteral("state")).toString() ==
        QLatin1String("unavailable"))
      _impl->healthCache.remove(context.drive);
    return Reply::ok(result);
  }
  QJsonObject result = readHealthOverview(context, cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The NVMe sample request was cancelled"));
  const QString state = result.value(QStringLiteral("state")).toString();
  if (state == QLatin1String("ok")) {
    const QString sample = result.value(QStringLiteral("sampleUpdated")).toString();
    auto it = _impl->healthCache.find(context.drive);
    if (it != _impl->healthCache.end()) {
      if (it->sample == sample)
        mergeHealthDetail(&result, it->detail);
      else
        _impl->healthCache.erase(it);
    }
  } else if (state == QLatin1String("unavailable")) {
    _impl->healthCache.remove(context.drive);
  }
  result.insert(QStringLiteral("sampled"), true);
  return Reply::ok(result);
}


Reply DeviceService::setMountPoint(const QJsonObject &request, const CancelToken &cancel)
{
  const auto interrupted = [&]() {
    return cancel.cancelled() || QThread::currentThread()->isInterruptionRequested();
  };
  if (interrupted())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("Mount point setup was cancelled."));
  const QString operation = request.value(QStringLiteral("operation")).toString().trimmed();
  if (operation != QLatin1String("inspect") && operation != QLatin1String("save")
      && operation != QLatin1String("move"))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("Unknown mount point operation."));

  ResolvedMountDevice resolved = resolveMountDevice(request, cancel);
  if (!resolved.ok) {
    if (resolved.cancelled)
      return Reply::fail(QStringLiteral("cancelled"),
                         QStringLiteral("Mount point setup was cancelled."));
    return Reply::fail(resolved.code, resolved.message);
  }
  if (interrupted())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("Mount point setup was cancelled."));

  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  if (interrupted())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("Mount point setup was cancelled."));
  int index = snapshot.byPath.value(resolved.block.objectPath, -1);
  if (index < 0)
    index = findBlockIndex(snapshot, resolved.block.device);
  if (index < 0)
    return Reply::fail(QStringLiteral("invalid-device"),
                       QStringLiteral("The selected device is no longer available."));
  const UDisksBlockInfo block = snapshot.blocks.at(index);
  if (!block.hasFilesystem || !mountpoint::isSupportedFilesystem(block.idType))
    return Reply::fail(QStringLiteral("unsupported-filesystem"),
                       QStringLiteral("This filesystem cannot be configured here."));
  if (!mountpoint::validUuid(block.uuid) || block.uuid != resolved.block.uuid
      || block.idType != resolved.block.idType)
    return Reply::fail(QStringLiteral("invalid-device"),
                       QStringLiteral("The filesystem changed. Reopen Set mount point."));
  // fstab names the filesystem by UUID, so a cloned disk with the same UUID
  // would make the entry ambiguous.
  int uuidMatches = 0;
  for (const UDisksBlockInfo &candidate : snapshot.blocks) {
    if (candidate.uuid == block.uuid)
      ++uuidMatches;
  }
  if (uuidMatches != 1)
    return Reply::fail(QStringLiteral("ambiguous-device"),
                       QStringLiteral("The filesystem UUID cannot identify this device uniquely."));

  const QString target = request.value(QStringLiteral("target")).toString();
  const QString oldPath = request.value(QStringLiteral("oldPath")).toString();

  // inspect only reads the current setup to fill in the dialog.
  if (operation == QLatin1String("inspect")) {
    const MountConfigAnalysis analysis = analyzeMountConfig(snapshot, index, QString(), false);
    if (analysis.conflict)
      return Reply::ok(structuredFailure(analysis.code, analysis.message, false));
    const bool managed = analysis.hasManaged;
    mountpoint::MountSettings settings;
    if (managed) {
      QString parseError;
      if (!mountpoint::parseManagedOptions(analysis.managedItem.opts, block.idType,
                                           &settings, &parseError))
        return Reply::ok(structuredFailure(QStringLiteral("fstab-conflict"), parseError, false));
    }
    const ExistingMountUnitSearch existing = existingMountUnits(block, &cancel, true);
    if (existing.cancelled || interrupted())
      return Reply::fail(QStringLiteral("cancelled"),
                         QStringLiteral("Mount point setup was cancelled."));
    if (existing.units.size() > 1)
      return Reply::ok(structuredFailure(
          QStringLiteral("unit-conflict"),
          QStringLiteral("Multiple systemd mount units configure this filesystem."), false));
    if (managed && !existing.units.isEmpty())
      return Reply::ok(structuredFailure(
          QStringLiteral("unit-conflict"),
          QStringLiteral("An existing systemd unit configures this filesystem."), false));
    const ExistingMountUnit *existingUnit =
        !managed && existing.units.size() == 1 ? &existing.units.first() : nullptr;
    if (existingUnit != nullptr) {
      settings = mountpoint::mountedOptionsSettings(
          existingUnit->options, QString(), block.idType);
      settings.startup = existingUnit->enabled;
    }
    // The active kernel mount is the authority for current options and the
    // mount path, even when the app has a saved fstab entry or an existing
    // systemd unit. Startup and user mount policy exist only in fstab or the
    // unit, so those stay from the saved configuration.
    MountEntry liveMount;
    int liveCount = 0;
    for (const MountEntry &entry : mountEntries()) {
      if (!mountSourceMatchesDevice(entry, block))
        continue;
      liveMount = entry;
      ++liveCount;
    }
    QString suggestedTarget;
    if (liveCount == 1) {
      const mountpoint::MountSettings live = mountpoint::mountedOptionsSettings(
          liveMount.options, liveMount.superOptions, block.idType);
      settings.readOnly = live.readOnly;
      settings.executable = live.executable;
      settings.suid = live.suid;
      settings.deviceNodes = live.deviceNodes;
      settings.options = live.options;
      if (!managed && existingUnit == nullptr)
        settings.allowUserMount = live.allowUserMount;
      const QString livePath = QDir::cleanPath(liveMount.mountPoint);
      if (mountpoint::validDestinationPath(livePath))
        suggestedTarget = livePath;
    }
    if (suggestedTarget.isEmpty()) {
      if (managed) {
        suggestedTarget = analysis.managed.dir;
      } else if (existingUnit != nullptr
                 && mountpoint::validDestinationPath(QDir::cleanPath(existingUnit->where))) {
        suggestedTarget = QDir::cleanPath(existingUnit->where);
      } else {
        const QString hint = request.value(QStringLiteral("target")).toString();
        if (mountpoint::validDestinationPath(hint)) {
          suggestedTarget = hint;
        } else {
          for (const QString &candidate : block.mountPoints) {
            if (mountpoint::validDestinationPath(candidate)) {
              suggestedTarget = candidate;
              break;
            }
          }
        }
      }
    }
    QJsonObject result;
    result.insert(QStringLiteral("ok"), true);
    result.insert(QStringLiteral("saved"), managed);
    result.insert(QStringLiteral("managed"), managed);
    result.insert(QStringLiteral("target"), suggestedTarget);
    result.insert(QStringLiteral("device"), block.device);
    result.insert(QStringLiteral("fstype"), block.idType);
    result.insert(QStringLiteral("uuid"), block.uuid);
    result.insert(QStringLiteral("readOnly"), settings.readOnly);
    result.insert(QStringLiteral("executable"), settings.executable);
    result.insert(QStringLiteral("suid"), settings.suid);
    result.insert(QStringLiteral("deviceNodes"), settings.deviceNodes);
    result.insert(QStringLiteral("startup"), settings.startup);
    result.insert(QStringLiteral("allowUserMount"), settings.allowUserMount);
    result.insert(QStringLiteral("options"), settings.options);
    return Reply::ok(result);
  }

  if (!mountpoint::validDestinationPath(target))
    return Reply::fail(QStringLiteral("invalid-path"),
                       QStringLiteral("Choose a destination outside the system directories using ordinary directory names."));
  const QString unitName = mountpoint::escapeMountUnitName(target);
  if (unitName.isEmpty())
    return Reply::fail(QStringLiteral("invalid-path"),
                       QStringLiteral("Could not derive a systemd name for that path."));

  QString desiredOptions;
  FstabEntryData desired;
  QString requestedOptions;
  mountpoint::MountSettings settings;
  if (operation == QLatin1String("save")) {
    QString error;
    if (!parseMountSettings(request, &settings, &error))
      return Reply::fail(QStringLiteral("invalid-options"), error);
    if (!mountpoint::buildMountOptions(settings, block.idType, &desiredOptions, &error))
      return Reply::fail(QStringLiteral("invalid-options"), error);
    desired = FstabEntryData{resolved.stable, target, block.idType, desiredOptions, 0, 0};
  } else {
    if (!mountpoint::validMoveSourcePath(oldPath))
      return Reply::fail(QStringLiteral("invalid-path"),
                         QStringLiteral("The previous mount path cannot be moved safely."));
    if (oldPath == target)
      return Reply::fail(QStringLiteral("invalid-path"),
                         QStringLiteral("The destination is the current mount path."));
    if (requestHasMountSettings(request)) {
      QString error;
      if (!parseMountSettings(request, &settings, &error))
        return Reply::fail(QStringLiteral("invalid-options"), error);
      if (!mountpoint::buildMountOptions(settings, block.idType, &requestedOptions, &error))
        return Reply::fail(QStringLiteral("invalid-options"), error);
    }
  }

  const MountConfigAnalysis analysis = analyzeMountConfig(snapshot, index, target, true);
  if (analysis.conflict)
    return Reply::fail(analysis.code, analysis.message);

  if (operation == QLatin1String("move")) {
    const auto moveFailure = [&](const QString &code, const QString &message,
                                 const QJsonObject &extra = QJsonObject()) {
      QJsonObject fields = extra;
      fields.insert(QStringLiteral("target"), target);
      if (!oldPath.isEmpty())
        fields.insert(QStringLiteral("oldPath"), oldPath);
      QString text = message;
      if (!text.contains(QLatin1String("saved"), Qt::CaseInsensitive))
        text += QStringLiteral(" The saved configuration remains for %1.").arg(target);
      return structuredFailureReply(code, text, true, fields);
    };
    if (!analysis.hasManaged || analysis.managed.dir != target)
      return Reply::fail(QStringLiteral("config-changed"),
                         QStringLiteral("The saved mount configuration changed. Reopen Set mount point."));
    if (!requestedOptions.isEmpty()
        && !mountOptionsEquivalent(requestedOptions, analysis.managed.opts))
      return Reply::fail(QStringLiteral("config-changed"),
                         QStringLiteral("The saved mount settings changed. Reopen Set mount point."));
    desiredOptions = analysis.managed.opts;
    desired = analysis.managed;
    if (interrupted())
      return moveFailure(QStringLiteral("cancelled"),
                         QStringLiteral("Mount point setup was cancelled."));
    // Check everything that can fail before the old mount is taken down.
    const MountInspection oldState = inspectMountState(oldPath, block);
    if (!oldState.ok)
      return Reply::fail(oldState.code, oldState.message);
    if (!oldState.mountedAtTarget || oldState.deviceMounts.size() != 1
        || oldState.mountedPath != oldPath)
      return Reply::fail(QStringLiteral("mount-changed"),
                         QStringLiteral("The previous mount changed. Reopen Set mount point."));
    const MountInspection targetState = inspectMountState(target, block);
    if (!targetState.ok)
      return Reply::fail(targetState.code, targetState.message);
    if (targetState.mountedAtTarget)
      return Reply::fail(QStringLiteral("mount-changed"),
                         QStringLiteral("The destination is already mounted. Reopen Set mount point."));
    const PathCheck destPath = checkTrustedDestination(target, false);
    if (!destPath.ok)
      return moveFailure(destPath.code, destPath.message);
    const PathCheck oldPathCheck = checkMoveSourcePath(oldPath);
    if (!oldPathCheck.ok)
      return moveFailure(oldPathCheck.code, oldPathCheck.message);
    const SystemdUnitState targetUnit = querySystemdUnit(unitName, &cancel, true);
    if (targetUnit.cancelled || interrupted())
      return moveFailure(QStringLiteral("cancelled"),
                         QStringLiteral("Mount point setup was cancelled."));
    if (!targetUnit.ok) {
      const PathCheck failure = systemdFailure(unitName, targetUnit.errorName,
                                               targetUnit.error, targetUnit.cancelled,
                                               targetUnit.timedOut);
      return moveFailure(failure.code, failure.message);
    }
    if (!targetUnit.exists)
      return moveFailure(QStringLiteral("unit-unavailable"),
                         QStringLiteral("The saved mount unit is not available. Reopen Set mount point."));
    if (!generatedUnitMatches(targetUnit, target, block, desiredOptions, false))
      return moveFailure(QStringLiteral("unit-conflict"),
                         QStringLiteral("An existing systemd unit owns the destination."));
    const QString automountUnit = unitName.left(unitName.size() - 6)
        + QStringLiteral(".automount");
    const SystemdUnitState automountState = querySystemdUnit(automountUnit, &cancel, true);
    if (automountState.cancelled || interrupted())
      return moveFailure(QStringLiteral("cancelled"),
                         QStringLiteral("Mount point setup was cancelled."));
    if (!automountState.ok) {
      const PathCheck failure = systemdFailure(automountUnit, automountState.errorName,
                                               automountState.error, automountState.cancelled,
                                               automountState.timedOut);
      return moveFailure(failure.code, failure.message);
    }
    if (automountState.exists)
      return moveFailure(QStringLiteral("unit-conflict"),
                         QStringLiteral("An existing automount unit owns the destination."));
    const QString restoreType = oldState.deviceMounts.at(0).fsType.isEmpty()
        ? block.idType : oldState.deviceMounts.at(0).fsType;
    const QString restoreOptions = restoreMountOptions(oldState.deviceMounts.at(0));
    if (interrupted())
      return moveFailure(QStringLiteral("cancelled"),
                         QStringLiteral("Mount point setup was cancelled."));
    const UnmountOutcome unmounted = unmountForMove(block);
    if (!unmounted.ok)
      return moveFailure(unmounted.code, unmounted.message);
    if (interrupted()) {
      const MountRestoreOutcome restored = restorePreviousMount(oldPath, block, restoreType,
                                                               restoreOptions);
      QString message = QStringLiteral("Mount point setup was cancelled before the new mount was started.");
      if (restored.restored) {
        message += QStringLiteral(" The previous mount at %1 was restored.").arg(oldPath);
      } else {
        message += QStringLiteral(" The previous mount at %1 could not be restored.").arg(oldPath);
        if (!restored.message.isEmpty())
          message += QLatin1Char(' ') + restored.message;
      }
      message += QStringLiteral(" The saved configuration remains for %1.").arg(target);
      QJsonObject extra;
      extra.insert(QStringLiteral("target"), target);
      extra.insert(QStringLiteral("oldPath"), oldPath);
      extra.insert(QStringLiteral("restored"), restored.restored);
      return Reply::ok(structuredFailure(QStringLiteral("cancelled"), message, true, extra));
    }
    const MountStartOutcome started = startGeneratedMount(unitName, block, target);
    if (started.mounted) {
      QJsonObject result;
      result.insert(QStringLiteral("ok"), true);
      result.insert(QStringLiteral("saved"), true);
      result.insert(QStringLiteral("outcome"), QStringLiteral("mounted"));
      result.insert(QStringLiteral("target"), target);
      result.insert(QStringLiteral("oldPath"), oldPath);
      return Reply::ok(result);
    }
    // The new mount failed, so put the old one back.
    const MountRestoreOutcome restored = restorePreviousMount(oldPath, block, restoreType,
                                                             restoreOptions);
    QString message = started.message.isEmpty()
        ? QStringLiteral("The new mount unit failed.") : started.message;
    if (restored.restored) {
      message += QStringLiteral(" The previous mount at %1 was restored. The saved configuration remains for %2.")
                     .arg(oldPath, target);
    } else {
      message += QStringLiteral(" The previous mount at %1 could not be restored. The saved configuration remains for %2.")
                     .arg(oldPath, target);
      if (!restored.message.isEmpty())
        message += QLatin1Char(' ') + restored.message;
    }
    QJsonObject extra;
    extra.insert(QStringLiteral("target"), target);
    extra.insert(QStringLiteral("oldPath"), oldPath);
    extra.insert(QStringLiteral("restored"), restored.restored);
    const QString code = started.code.isEmpty() ? QStringLiteral("mount-failed") : started.code;
    return Reply::ok(structuredFailure(code, message, true, extra));
  }

  const MountInspection initialMount = inspectMountState(target, block);
  if (!initialMount.ok)
    return Reply::fail(initialMount.code, initialMount.message);
  const PathCheck destPath = checkTrustedDestination(target, initialMount.mountedAtTarget);
  if (!destPath.ok)
    return Reply::fail(destPath.code, destPath.message);
  if (initialMount.mountedElsewhere) {
    const PathCheck oldPathCheck = checkMoveSourcePath(initialMount.mountedPath);
    if (!oldPathCheck.ok)
      return Reply::fail(oldPathCheck.code, oldPathCheck.message);
  }
  const QString managedOldPath = analysis.hasManaged ? analysis.managed.dir : QString();
  const QString oldUnitName = managedOldPath.isEmpty()
      ? QString() : mountpoint::escapeMountUnitName(managedOldPath);
  const PathCheck unitConflict = checkSystemdConflicts(
      unitName, oldUnitName, target, block,
      analysis.hasManaged ? &analysis.managed : nullptr, &cancel);
  if (!unitConflict.ok)
    return Reply::fail(unitConflict.code, unitConflict.message);
  if (interrupted())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("Mount point setup was cancelled."));
  const SystemdUnitState beforeUnit = querySystemdUnit(unitName, &cancel, true);
  if (beforeUnit.cancelled || interrupted())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("Mount point setup was cancelled."));
  const bool beforeExisted = beforeUnit.ok && beforeUnit.exists;
  if (interrupted())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("Mount point setup was cancelled."));
  // Saving unchanged settings must not ask for authorization again. The
  // existing managed fstab entry is the authority; only write and reload when
  // the saved entry or the generated systemd unit differs from the request.
  const bool configUnchanged = analysis.hasManaged && sameFstabData(analysis.managed, desired);
  ConfigWriteOutcome written;
  if (configUnchanged) {
    written.ok = true;
    written.saved = true;
  } else {
    written = saveFstabConfiguration(block, analysis, desired);
    if (!written.ok) {
      if (written.saved)
        return structuredFailureReply(written.code, written.message, true,
                                      QJsonObject{{QStringLiteral("target"), target}});
      return Reply::fail(written.code, written.message);
    }
  }
  // From here on the configuration is saved, and every failure says so.
  if (interrupted()) {
    return structuredFailureReply(
        QStringLiteral("cancelled"),
        QStringLiteral("Mount point setup was cancelled after the configuration was saved. The saved configuration remains for %1.").arg(target),
        true, QJsonObject{{QStringLiteral("target"), target}});
  }
  const bool unitCurrent = configUnchanged && beforeUnit.ok && beforeUnit.exists
      && generatedUnitMatches(beforeUnit, target, block, desiredOptions, true);
  ReloadOutcome reload;
  if (unitCurrent) {
    reload.ok = true;
  } else {
    reload = reloadSystemdAndVerify(unitName, target, block, desiredOptions, beforeExisted);
    if (!reload.ok) {
      QString message = reload.message;
      if (!message.contains(QLatin1String("saved"), Qt::CaseInsensitive))
        message += QStringLiteral(" The saved configuration remains for %1.").arg(target);
      return structuredFailureReply(reload.code, message, true,
                                    QJsonObject{{QStringLiteral("target"), target}});
    }
  }
  const MountInspection afterMount = inspectMountState(target, block);
  if (!afterMount.ok) {
    const QString message = afterMount.message
        + QStringLiteral(" The saved configuration remains for %1.").arg(target);
    return structuredFailureReply(afterMount.code, message, true,
                                  QJsonObject{{QStringLiteral("target"), target}});
  }
  if (afterMount.mountedAtTarget) {
    QJsonObject result;
    result.insert(QStringLiteral("ok"), true);
    result.insert(QStringLiteral("saved"), true);
    result.insert(QStringLiteral("outcome"), QStringLiteral("unchanged"));
    result.insert(QStringLiteral("target"), target);
    result.insert(QStringLiteral("oldPath"), managedOldPath);
    return Reply::ok(result);
  }
  if (interrupted()) {
    QString message = QStringLiteral("Mount point setup was cancelled. The saved configuration remains for %1.").arg(target);
    if (afterMount.mountedElsewhere)
      message += QStringLiteral(" The disk is still mounted at %1.").arg(afterMount.mountedPath);
    else
      message += QStringLiteral(" The disk is not mounted at the new path.");
    return structuredFailureReply(QStringLiteral("cancelled"), message, true,
                                  QJsonObject{{QStringLiteral("target"), target}});
  }
  if (afterMount.mountedElsewhere) {
    const QString currentOldPath = afterMount.mountedPath;
    const PathCheck oldPathCheck = checkMoveSourcePath(currentOldPath);
    if (!oldPathCheck.ok) {
      const QString message = oldPathCheck.message
          + QStringLiteral(" The saved configuration remains for %1.").arg(target);
      return structuredFailureReply(oldPathCheck.code, message, true,
                                    QJsonObject{{QStringLiteral("target"), target}});
    }
    QJsonObject result;
    result.insert(QStringLiteral("ok"), true);
    result.insert(QStringLiteral("saved"), true);
    result.insert(QStringLiteral("outcome"), QStringLiteral("confirmMove"));
    result.insert(QStringLiteral("target"), target);
    result.insert(QStringLiteral("oldPath"), currentOldPath);
    return Reply::ok(result);
  }
  const MountStartOutcome started = startGeneratedMount(unitName, block, target);
  if (started.mounted) {
    QJsonObject result;
    result.insert(QStringLiteral("ok"), true);
    result.insert(QStringLiteral("saved"), true);
    result.insert(QStringLiteral("outcome"), QStringLiteral("mounted"));
    result.insert(QStringLiteral("target"), target);
    result.insert(QStringLiteral("oldPath"), managedOldPath);
    return Reply::ok(result);
  }
  QString message = started.message.isEmpty()
      ? QStringLiteral("The mount unit failed.") : started.message;
  message += QStringLiteral(" No previous mount was restored. The saved configuration remains for %1.").arg(target);
  QJsonObject extra;
  extra.insert(QStringLiteral("target"), target);
  extra.insert(QStringLiteral("restored"), false);
  const QString code = started.code.isEmpty() ? QStringLiteral("mount-failed") : started.code;
  return Reply::ok(structuredFailure(code, message, true, extra));
}


Reply DeviceService::mount(const QJsonObject &request,
                           const CancelToken &cancel) {
  const QString device =
      request.value(QStringLiteral("device")).toString().trimmed();
  if (device.contains(QChar::Null))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A device is required"));
  if (device.startsWith(QLatin1String("admin://"))) {
    QString error;
    if (!ensureAdminMounted(_impl->admin, &error, cancel))
      return Reply::fail(cancel.cancelled() ? QStringLiteral("cancelled")
                                            : QStringLiteral("mount-failed"),
                         error);
    return Reply::ok(QJsonObject{
        {QStringLiteral("device"), device},
        {QStringLiteral("path"), adminVirtualRoot()},
        {QStringLiteral("mountPath"), adminVirtualRoot()},
        {QStringLiteral("mounted"), true},
        {QStringLiteral("gvfs"), true},
        {QStringLiteral("admin"), true},
    });
  }
  // Network and portable volumes are mounted by GVfs, not UDisks.
  if (request.value(QStringLiteral("gvfs")).toBool() ||
      device.contains(QLatin1String("://"))) {
    QString error;
    const QString mountPath = gvfsMountUri(
        device,
        request.value(QStringLiteral("username")).toString(),
        request.value(QStringLiteral("password")).toString(),
        cancel, &error);
    if (cancel.cancelled())
      return Reply::fail(QStringLiteral("cancelled"),
                         QStringLiteral("The mount request was cancelled"));
    if (mountPath.isEmpty())
      return Reply::fail(QStringLiteral("mount-failed"),
                         error.isEmpty()
                             ? QStringLiteral("Could not mount %1").arg(device)
                             : error);
    return Reply::ok(QJsonObject{
        {QStringLiteral("device"), device},
        {QStringLiteral("path"), mountPath},
        {QStringLiteral("mountPath"), mountPath},
        {QStringLiteral("mounted"), true},
        {QStringLiteral("gvfs"), true},
    });
  }
  if (!device.startsWith(QLatin1String("/dev/")))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A block device path is required"));
  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The mount request was cancelled"));
  if (snapshot.blocks.isEmpty() && !QDBusConnection::systemBus().isConnected())
    return Reply::fail(QStringLiteral("unavailable"),
                       QStringLiteral("UDisks2 is not available on the system bus"));
  const int index = findBlockIndex(snapshot, device);
  if (index < 0)
    return Reply::fail(QStringLiteral("not-found"),
                       QStringLiteral("The device was not found"));
  const UDisksBlockInfo block = snapshot.blocks.at(index);
  if (!block.hasFilesystem)
    return Reply::fail(QStringLiteral("mount-failed"),
                       QStringLiteral("The device has no mountable filesystem"));
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), false);
  const UDisksReply reply = callUDisks(
      block.objectPath, QString::fromLatin1(kUDisksFilesystemInterface),
      QStringLiteral("Mount"), QVariantList{QVariant::fromValue(options)},
      cancel);
  if (reply.cancelled || cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The mount request was cancelled"));
  if (!reply.ok)
    return Reply::fail(QStringLiteral("mount-failed"),
                       udisksErrorMessage(reply, QStringLiteral("Could not mount %1").arg(device)));
  QString mountPath = reply.arguments.isEmpty()
                          ? QString()
                          : variantText(reply.arguments.at(0)).trimmed();
  if (!mountPath.startsWith(QLatin1Char('/')))
    mountPath.clear();
  // UDisks can succeed without naming the path. Ask the mount table, then
  // read the devices again.
  if (mountPath.isEmpty())
    mountPath = mountPointForDevice(device);
  if (mountPath.isEmpty()) {
    const UDisksSnapshot refreshed = readUDisksSnapshot(cancel);
    const int refreshedIndex = findBlockIndex(refreshed, device);
    if (refreshedIndex >= 0) {
      for (const QString &candidate : refreshed.blocks.at(refreshedIndex).mountPoints) {
        if (candidate.startsWith(QLatin1Char('/'))) {
          mountPath = candidate;
          break;
        }
      }
    }
  }
  if (mountPath.isEmpty())
    return Reply::fail(
        QStringLiteral("mount-failed"),
        QStringLiteral("Mounted, but the mount point could not be found"));
  return Reply::ok(QJsonObject{
      {QStringLiteral("device"), device},
      {QStringLiteral("path"), mountPath},
      {QStringLiteral("mountPath"), mountPath},
      {QStringLiteral("mounted"), true},
  });
}

Reply DeviceService::unlock(const QJsonObject &request,
                            const CancelToken &cancel) {
  const QString device =
      request.value(QStringLiteral("device")).toString().trimmed();
  // Every way out of this function wipes its copies of the passphrase.
  QString secret = request.value(QStringLiteral("secret")).toString();
  if (!device.startsWith(QLatin1String("/dev/")) ||
      device.contains(QChar::Null)) {
    secret.fill(QChar(0));
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A block device path is required"));
  }
  if (secret.isEmpty()) {
    secret.fill(QChar(0));
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A passphrase is required"));
  }
  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  if (cancel.cancelled()) {
    secret.fill(QChar(0));
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The unlock request was cancelled"));
  }
  const int index = findBlockIndex(snapshot, device);
  if (index < 0) {
    secret.fill(QChar(0));
    if (snapshot.blocks.isEmpty() && !QDBusConnection::systemBus().isConnected())
      return Reply::fail(QStringLiteral("unavailable"),
                         QStringLiteral("UDisks2 is not available on the system bus"));
    return Reply::fail(QStringLiteral("not-found"),
                       QStringLiteral("The device was not found"));
  }
  const UDisksBlockInfo block = snapshot.blocks.at(index);
  if (!block.hasEncrypted) {
    secret.fill(QChar(0));
    return Reply::fail(QStringLiteral("unlock-failed"),
                       QStringLiteral("This device is not encrypted"));
  }
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), false);
  QByteArray passphrase = secret.toUtf8();
  secret.fill(QChar(0));
  QVariantList arguments;
  arguments.append(QString::fromUtf8(passphrase));
  arguments.append(QVariant::fromValue(options));
  const UDisksReply reply = callUDisks(
      block.objectPath, QString::fromLatin1(kUDisksEncryptedInterface),
      QStringLiteral("Unlock"), arguments, cancel);
  passphrase.fill('\0');
  for (QVariant &argument : arguments) {
    if (argument.metaType().id() == QMetaType::QString)
      argument = QVariant(QString());
  }
  arguments.clear();
  if (reply.cancelled || cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The unlock request was cancelled"));
  if (!reply.ok)
    return Reply::fail(QStringLiteral("unlock-failed"),
                       udisksErrorMessage(reply, QStringLiteral("Could not unlock %1").arg(device)));

  // UDisks answers with the unlocked device. Read the devices again to find
  // it, then try to mount it.
  QString cleartextRef = reply.arguments.isEmpty()
                             ? QString()
                             : variantText(reply.arguments.at(0)).trimmed();
  const UDisksSnapshot refreshed = readUDisksSnapshot(cancel);
  if (cleartextRef.isEmpty())
    cleartextRef = block.cleartextDevice;
  const int childIndex = findBlockIndex(refreshed, cleartextRef);
  QString cleartextDevice;
  bool mounted = false;
  QString mountPath;
  if (childIndex >= 0) {
    const UDisksBlockInfo &clear = refreshed.blocks.at(childIndex);
    cleartextDevice = clear.device;
    if (clear.hasFilesystem) {
      const UDisksReply mountReply = callUDisks(
          clear.objectPath, QString::fromLatin1(kUDisksFilesystemInterface),
          QStringLiteral("Mount"), QVariantList{QVariant::fromValue(options)},
          cancel);
      if (!mountReply.cancelled && mountReply.ok) {
        mountPath = mountReply.arguments.isEmpty()
                        ? QString()
                        : variantText(mountReply.arguments.at(0)).trimmed();
        if (mountPath.startsWith(QLatin1Char('/'))) {
          mounted = true;
        } else {
          mountPath.clear();
        }
      } else if (mountReply.cancelled || cancel.cancelled()) {
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The unlock request was cancelled"));
      }
      // It may have been mounted already, for example by an automounter.
      if (!mounted) {
        for (const QString &candidate : clear.mountPoints) {
          if (candidate.startsWith(QLatin1Char('/'))) {
            mountPath = candidate;
            mounted = true;
            break;
          }
        }
      }
    }
  } else if (cleartextRef.startsWith(QLatin1String("/dev/"))) {
    cleartextDevice = cleartextRef;
  }
  if (mountPath.isEmpty() && !cleartextDevice.isEmpty())
    mountPath = mountPointForDevice(cleartextDevice);
  if (mountPath.isEmpty() && !cleartextDevice.isEmpty())
    mountPath = mountPointForDevice(device);
  if (!mountPath.isEmpty())
    mounted = true;
  return Reply::ok(QJsonObject{
      {QStringLiteral("device"), device},
      {QStringLiteral("cleartextDevice"), cleartextDevice},
      {QStringLiteral("unlocked"), true},
      {QStringLiteral("mounted"), mounted},
      {QStringLiteral("path"), mountPath},
      {QStringLiteral("mountPath"), mountPath},
  });
}

Reply DeviceService::unmount(const QJsonObject &request,
                             const CancelToken &cancel) {
  const QString device =
      request.value(QStringLiteral("device")).toString().trimmed();
  if (device.contains(QChar::Null))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A device is required"));
  if (device.startsWith(QLatin1String("admin://"))) {
    unmountAdmin(_impl->admin);
    return Reply::ok(QJsonObject{
        {QStringLiteral("device"), device},
        {QStringLiteral("mounted"), false},
        {QStringLiteral("gvfs"), true},
    });
  }
  if (request.value(QStringLiteral("gvfs")).toBool() ||
      device.contains(QLatin1String("://"))) {
    QString error;
    if (!gvfsUnmountUri(device, cancel, &error)) {
      if (cancel.cancelled())
        return Reply::fail(QStringLiteral("cancelled"),
                           QStringLiteral("The unmount request was cancelled"));
      return Reply::fail(
          QStringLiteral("unmount-failed"),
          error.isEmpty() ? QStringLiteral("Could not unmount %1").arg(device)
                          : error);
    }
    return Reply::ok(QJsonObject{
        {QStringLiteral("device"), device},
        {QStringLiteral("mounted"), false},
        {QStringLiteral("gvfs"), true},
    });
  }
  if (!device.startsWith(QLatin1String("/dev/")))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A block device path is required"));
  const QString rootDevice =
      QString::fromLocal8Bit(QStorageInfo::root().device());
  const QString canonicalRoot = QFileInfo(rootDevice).canonicalFilePath();
  if (device == rootDevice ||
      (!canonicalRoot.isEmpty() &&
       QFileInfo(device).canonicalFilePath() == canonicalRoot))
    return Reply::fail(QStringLiteral("refused"),
                       QStringLiteral("The system disk cannot be unmounted"));
  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The unmount request was cancelled"));
  if (snapshot.blocks.isEmpty() && !QDBusConnection::systemBus().isConnected())
    return Reply::fail(QStringLiteral("unavailable"),
                       QStringLiteral("UDisks2 is not available on the system bus"));
  const int index = findBlockIndex(snapshot, device);
  if (index < 0)
    return Reply::fail(QStringLiteral("not-found"),
                       QStringLiteral("The device was not found"));
  const UDisksBlockInfo block = snapshot.blocks.at(index);
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), false);
  const UDisksReply reply = callUDisks(
      block.objectPath, QString::fromLatin1(kUDisksFilesystemInterface),
      QStringLiteral("Unmount"), QVariantList{QVariant::fromValue(options)},
      cancel);
  if (reply.cancelled || cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The unmount request was cancelled"));
  if (!reply.ok)
    return Reply::fail(QStringLiteral("unmount-failed"),
                       udisksErrorMessage(reply, QStringLiteral("Could not unmount %1").arg(device)));
  return Reply::ok(QJsonObject{
      {QStringLiteral("device"), device},
      {QStringLiteral("mounted"), false},
  });
}

Reply DeviceService::lock(const QJsonObject &request,
                          const CancelToken &cancel) {
  const QString device =
      request.value(QStringLiteral("device")).toString().trimmed();
  if (!device.startsWith(QLatin1String("/dev/")) ||
      device.contains(QChar::Null))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A block device path is required"));
  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The lock request was cancelled"));
  const int index = findBlockIndex(snapshot, device);
  if (index < 0)
    return Reply::fail(QStringLiteral("not-found"),
                       QStringLiteral("The device was not found"));
  UDisksBlockInfo encrypted = snapshot.blocks.at(index);
  if (!encrypted.hasEncrypted) {
    for (const UDisksBlockInfo &candidate : snapshot.blocks) {
      if (!candidate.hasEncrypted || candidate.cleartextDevice.isEmpty())
        continue;
      if (candidate.cleartextDevice == encrypted.objectPath ||
          candidate.cleartextDevice == encrypted.device) {
        encrypted = candidate;
        break;
      }
    }
  }
  if (!encrypted.hasEncrypted)
    return Reply::fail(QStringLiteral("lock-failed"),
                       QStringLiteral("This device is not encrypted"));
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), false);
  const UDisksReply reply = callUDisks(
      encrypted.objectPath, QString::fromLatin1(kUDisksEncryptedInterface),
      QStringLiteral("Lock"), QVariantList{QVariant::fromValue(options)}, cancel);
  if (reply.cancelled || cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The lock request was cancelled"));
  if (!reply.ok)
    return Reply::fail(QStringLiteral("lock-failed"),
                       udisksErrorMessage(reply, QStringLiteral("Could not lock %1").arg(device)));
  return Reply::ok(QJsonObject{
      {QStringLiteral("device"), device},
      {QStringLiteral("locked"), true},
  });
}

Reply DeviceService::powerOff(const QJsonObject &request,
                              const CancelToken &cancel) {
  const QString device =
      request.value(QStringLiteral("device")).toString().trimmed();
  const QString requestedDrive =
      request.value(QStringLiteral("drive")).toString().trimmed();
  if ((device.isEmpty() && requestedDrive.isEmpty()) ||
      device.contains(QChar::Null) || requestedDrive.contains(QChar::Null))
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("A drive is required"));
  const UDisksSnapshot snapshot = readUDisksSnapshot(cancel);
  if (cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The power-off request was cancelled"));
  QString drivePath = requestedDrive;
  if (drivePath.isEmpty() && device.startsWith(QLatin1String("/dev/"))) {
    const int index = findBlockIndex(snapshot, device);
    if (index >= 0)
      drivePath = snapshot.blocks.at(index).drivePath;
  }
  if (drivePath.isEmpty() && snapshot.drives.contains(device))
    drivePath = device;
  if (drivePath.isEmpty())
    return Reply::fail(QStringLiteral("invalid-argument"),
                       QStringLiteral("The drive was not found"));
  QVariantMap options;
  options.insert(QStringLiteral("auth.no_user_interaction"), false);
  const UDisksReply reply = callUDisks(
      drivePath, QString::fromLatin1(kUDisksDriveInterface),
      QStringLiteral("PowerOff"), QVariantList{QVariant::fromValue(options)},
      cancel);
  if (reply.cancelled || cancel.cancelled())
    return Reply::fail(QStringLiteral("cancelled"),
                       QStringLiteral("The power-off request was cancelled"));
  if (!reply.ok)
    return Reply::fail(QStringLiteral("power-off-failed"),
                       udisksErrorMessage(reply, QStringLiteral("Could not power off the drive")));
  return Reply::ok(QJsonObject{
      {QStringLiteral("device"), device.isEmpty() ? drivePath : device},
      {QStringLiteral("drive"), drivePath},
      {QStringLiteral("poweredOff"), true},
  });
}


vb::Result<ListingResult> DeviceService::adminList(const QString &path, bool showHidden,
                                                    const CancelToken &cancel) {
  return adminListResult(_impl->admin, path, showHidden, cancel);
}

vb::Result<StatResult> DeviceService::adminStat(const QString &path,
                                                const CancelToken &cancel) {
  return adminStatResult(_impl->admin, path, cancel);
}

vb::Result<CapabilitiesResult> DeviceService::adminCapabilities(
    const QString &path, const CancelToken &cancel) {
  return adminCapabilitiesResult(_impl->admin, path, cancel);
}

vb::Result<SetExecutableResult> DeviceService::adminSetExecutable(
    const QString &path, bool executable, const CancelToken &cancel) {
  return adminSetExecutableResult(_impl->admin, path, executable, cancel);
}

vb::Result<UsageResult> DeviceService::adminUsage(const QString &path,
                                                  const CancelToken &cancel) {
  return adminUsageResult(_impl->admin, path, cancel);
}

Reply DeviceService::adminSearch(const QString &path, const QString &query,
                                 bool showHidden, int limit,
                                 const CancelToken &cancel) {
  return adminSearchResult(_impl->admin, path, query, showHidden, limit,
                           cancel);
}

Reply DeviceService::adminOpen(const QString &path, const CancelToken &cancel) {
  QString error;
  if (!adminOpenPath(_impl->admin, path, &error, cancel))
    return Reply::fail(QStringLiteral("failed"), error);
  return Reply::ok(QJsonObject{{QStringLiteral("path"), path}});
}

vb::Result<EntryOperationResult> DeviceService::adminMkdir(
    const QString &path, const CancelToken &cancel) {
  return adminMkdirResult(_impl->admin, path, cancel);
}

vb::Result<EntryOperationResult> DeviceService::adminNewFile(
    const QString &path, const CancelToken &cancel) {
  return adminNewFileResult(_impl->admin, path, cancel);
}

vb::Result<EntryOperationResult> DeviceService::adminRename(
    const QString &path, const QString &name, const CancelToken &cancel) {
  return adminRenameResult(_impl->admin, path, name, cancel);
}

vb::Result<DeleteResult> DeviceService::adminRemove(const DeleteRequest &request,
                                                    const QJsonValue &id,
                                                    const CancelToken &cancel) {
  return adminRemoveResult(_impl->admin, request, id, cancel);
}

vb::Result<TransferResult> DeviceService::adminCopy(const TransferRequest &request,
                                                    const QJsonValue &id,
                                                    const CancelToken &cancel) {
  return adminCopyResult(_impl->admin, request, id, cancel);
}

DeviceService::DeviceService(EventSink events)
    : _impl(std::make_unique<Impl>(std::move(events))) {}

DeviceService::~DeviceService() = default;

bool DeviceService::isAdminPath(const QString &path) {
  QString relative;
  return adminRelativePath(path, &relative);
}

bool DeviceService::usesAdminSession(const QString &command,
                                     const QJsonObject &request) {
  if (command == QLatin1String("list") || command == QLatin1String("stat") ||
      command == QLatin1String("capabilities") ||
      command == QLatin1String("usage") || command == QLatin1String("open") ||
      command == QLatin1String("mkdir") || command == QLatin1String("newFile") ||
      command == QLatin1String("rename") || command == QLatin1String("setExecutable"))
    return isAdminPath(requestFieldText(request, QStringLiteral("path")));
  if (command == QLatin1String("search"))
    return isAdminPath(requestFieldText(request, QStringLiteral("root")));

  const bool transfer = command == QLatin1String("copy") || command == QLatin1String("move");
  if (!transfer && command != QLatin1String("delete"))
    return false;
  if (transfer && isAdminPath(requestFieldText(request, QStringLiteral("destination"))))
    return true;
  const auto entries = request.value(transfer ? QStringLiteral("sources") : QStringLiteral("paths")).toArray();
  for (const QJsonValue &value : entries) {
    if (isAdminPath(requestPathText(value)))
      return true;
  }
  return false;
}
