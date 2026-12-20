.pragma library

// One authority for the network protocols the File Manager offers. GVfs
// performs the actual mounts; these entries only describe what the address
// field accepts, what a representative address looks like, and what the
// connection needs. Nextcloud and ownCloud are not separate protocols: they
// are WebDAV servers (dav/davs) and are reached through the same entries.
//
// `scheme` is what GVfs parses. `service` names a well-known HTTP path shape
// without becoming a client of its own. `auth` is "password", "key" or
// "guest" so the dialog and the mount path know what to ask for.

const PROTOCOLS = [
  {
    scheme: "sftp",
    label: "SFTP",
    auth: "key-or-password",
    secure: true,
    example: "sftp://user@host/folder"
  },
  {
    scheme: "smb",
    label: "SMB",
    auth: "password",
    secure: false,
    example: "smb://server/share"
  },
  {
    scheme: "ftp",
    label: "FTP",
    auth: "password",
    secure: false,
    example: "ftp://host/folder"
  },
  {
    scheme: "ftps",
    label: "FTPS",
    auth: "password",
    secure: true,
    example: "ftps://host/folder"
  },
  {
    scheme: "dav",
    label: "WebDAV",
    auth: "password",
    secure: false,
    service: "webdav",
    example: "dav://host/remote.php/dav/files/user"
  },
  {
    scheme: "davs",
    label: "WebDAV over TLS",
    auth: "password",
    secure: true,
    service: "nextcloud-owncloud",
    example: "davs://cloud.example.com/remote.php/dav/files/alice"
  },
  {
    scheme: "dav+sd",
    label: "WebDAV (DNS-SD)",
    auth: "guest",
    secure: false,
    example: "dav+sd://nas._webdav._tcp.local/"
  },
  {
    scheme: "davs+sd",
    label: "WebDAV over TLS (DNS-SD)",
    auth: "guest",
    secure: true,
    example: "davs+sd://nas._webdavs._tcp.local/"
  },
  {
    scheme: "nfs",
    label: "NFS",
    auth: "guest",
    secure: false,
    example: "nfs://server/export"
  },
  {
    scheme: "dns-sd",
    label: "DNS-SD discovery",
    auth: "guest",
    secure: false,
    example: "dns-sd://local/"
  },
  {
    scheme: "ssh",
    label: "SSH/SFTP",
    auth: "key-or-password",
    secure: true,
    example: "ssh://user@host/folder"
  },
  {
    scheme: "webdav",
    label: "WebDAV (alias)",
    auth: "password",
    secure: true,
    example: "webdav://cloud.example.com/remote.php/dav/files/alice"
  },
  {
    scheme: "ftpis",
    label: "FTPS (implicit)",
    auth: "password",
    secure: true,
    example: "ftpis://host/folder"
  },
  {
    scheme: "afp",
    label: "AFP",
    auth: "password",
    secure: false,
    example: "afp://server/share"
  },
  {
    scheme: "s3",
    label: "S3",
    auth: "key-or-password",
    secure: true,
    example: "s3://bucket.example.com/"
  },
  {
    scheme: "mtp",
    label: "MTP device",
    auth: "guest",
    secure: true,
    example: "mtp://[usb:001,004]/"
  },
  {
    scheme: "gphoto2",
    label: "Camera (gphoto2)",
    auth: "guest",
    secure: true,
    example: "gphoto2://[usb:001,005]/"
  },
  {
    scheme: "afc",
    label: "iOS device (AFC)",
    auth: "guest",
    secure: true,
    example: "afc://serial/"
  }
]

function protocols() {
  return PROTOCOLS
}

function schemes() {
  return PROTOCOLS.map(item => item.scheme)
}

function examples() {
  return PROTOCOLS.map(item => item.example)
}

function exampleAt(index) {
  if (PROTOCOLS.length === 0) return ""
  const at = Number(index)
  return PROTOCOLS[Math.abs(Number.isFinite(at) ? Math.trunc(at) : 0)
    % PROTOCOLS.length].example
}

function protocolFor(uri) {
  const text = String(uri ?? "").trim()
  const match = text.match(/^([A-Za-z][A-Za-z0-9+.-]*):\/\//)
  if (!match) return null
  const scheme = match[1].toLowerCase()
  for (let i = 0; i < PROTOCOLS.length; i++) {
    if (PROTOCOLS[i].scheme === scheme) return PROTOCOLS[i]
  }
  return null
}
