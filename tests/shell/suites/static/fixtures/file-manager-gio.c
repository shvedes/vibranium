/* A local GFile behind a synthetic sftp URI, with deterministic I/O faults. */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <gio/gio.h>
#include <poll.h>

#define FIXTURE_URI "sftp://vb-fixture.invalid"
#define PHONE_URI "mtp://[usb:001,042]/"
#define MOUNTED_PHONE_URI "mtp://fixture-phone-serial"

typedef GObject FixturePhone;
typedef GObjectClass FixturePhoneClass;

static void fixture_phone_volume_init(GVolumeIface *iface);
G_DEFINE_TYPE_WITH_CODE(FixturePhone, fixture_phone, G_TYPE_OBJECT,
                        G_IMPLEMENT_INTERFACE(G_TYPE_VOLUME, fixture_phone_volume_init))

static void fixture_phone_class_init(FixturePhoneClass *klass) { (void)klass; }
static void fixture_phone_init(FixturePhone *phone) { (void)phone; }

static char *phone_name(GVolume *volume) {
    const char *uri = g_object_get_data(G_OBJECT(volume), "uri");
    return g_strdup(g_str_equal(uri, PHONE_URI) ? "Fixture Android" : "Mounted Android");
}

static GMount *phone_mount(GVolume *volume) {
    (void)volume;
    return NULL;
}

static GFile *phone_activation_root(GVolume *volume) {
    return g_file_new_for_uri(g_object_get_data(G_OBJECT(volume), "uri"));
}

static char *phone_identifier(GVolume *volume, const char *kind) {
    (void)volume;
    return g_str_equal(kind, G_VOLUME_IDENTIFIER_KIND_UNIX_DEVICE)
        ? g_strdup("/dev/bus/usb/001/042") : NULL;
}

static void fixture_phone_volume_init(GVolumeIface *iface) {
    iface->get_name = phone_name;
    iface->get_mount = phone_mount;
    iface->get_activation_root = phone_activation_root;
    iface->get_identifier = phone_identifier;
}

GList *g_volume_monitor_get_volumes(GVolumeMonitor *monitor)
{
    GList *(*get_volumes)(GVolumeMonitor *) = dlsym(RTLD_NEXT, "g_volume_monitor_get_volumes");
    GList *volumes = get_volumes(monitor);
    if (g_getenv("VB_FM_REMOTE_FIXTURE")) {
        const char *uris[] = { PHONE_URI, MOUNTED_PHONE_URI };
        for (gsize i = 0; i < G_N_ELEMENTS(uris); ++i) {
            GObject *phone = g_object_new(fixture_phone_get_type(), NULL);
            g_object_set_data(phone, "uri", (gpointer)uris[i]);
            volumes = g_list_append(volumes, phone);
        }
    }
    return volumes;
}

typedef GObject FixturePhoneMount;
typedef GObjectClass FixturePhoneMountClass;

static void fixture_phone_mount_interface_init(GMountIface *iface);
G_DEFINE_TYPE_WITH_CODE(FixturePhoneMount, fixture_phone_mount, G_TYPE_OBJECT,
                        G_IMPLEMENT_INTERFACE(G_TYPE_MOUNT, fixture_phone_mount_interface_init))

static void fixture_phone_mount_class_init(FixturePhoneMountClass *klass) { (void)klass; }
static void fixture_phone_mount_init(FixturePhoneMount *mount) { (void)mount; }

static GFile *phone_mount_root(GMount *mount) {
    (void)mount;
    return g_file_new_for_uri(MOUNTED_PHONE_URI "/");
}

static char *phone_mount_name(GMount *mount) {
    (void)mount;
    return g_strdup("mtp");
}

static void fixture_phone_mount_interface_init(GMountIface *iface) {
    iface->get_root = phone_mount_root;
    iface->get_name = phone_mount_name;
}

GList *g_volume_monitor_get_mounts(GVolumeMonitor *monitor)
{
    GList *(*get_mounts)(GVolumeMonitor *) = dlsym(RTLD_NEXT, "g_volume_monitor_get_mounts");
    GList *mounts = get_mounts(monitor);
    if (g_getenv("VB_FM_REMOTE_FIXTURE"))
        mounts = g_list_append(mounts, g_object_new(fixture_phone_mount_get_type(), NULL));
    return mounts;
}

GFile *g_file_new_for_uri(const char *uri)
{
    GFile *(*open_uri)(const char *) = dlsym(RTLD_NEXT, "g_file_new_for_uri");
    if (!g_str_has_prefix(uri, FIXTURE_URI "/"))
        return open_uri(uri);

    char *prefix = g_filename_to_uri(g_getenv("VB_FM_REMOTE_FIXTURE"), NULL, NULL);
    char *mapped = g_strconcat(prefix, uri + sizeof(FIXTURE_URI) - 1, NULL);
    GFile *result = open_uri(mapped);
    g_free(mapped);
    g_free(prefix);
    return result;
}

char *g_file_get_uri(GFile *file)
{
    char *(*file_uri)(GFile *) = dlsym(RTLD_NEXT, "g_file_get_uri");
    char *uri = file_uri(file);
    char *prefix = g_filename_to_uri(g_getenv("VB_FM_REMOTE_FIXTURE"), NULL, NULL);
    if (g_str_has_prefix(uri, prefix) && uri[strlen(prefix)] == '/') {
        char *mapped = g_strconcat(FIXTURE_URI, uri + strlen(prefix), NULL);
        g_free(uri);
        uri = mapped;
    }
    g_free(prefix);
    return uri;
}

GFileInfo *g_file_query_info(GFile *file, const char *attrs, GFileQueryInfoFlags flags,
                             GCancellable *cancel, GError **error)
{
    GFileInfo *(*query)(GFile *, const char *, GFileQueryInfoFlags, GCancellable *, GError **)
        = dlsym(RTLD_NEXT, "g_file_query_info");
    char *name = g_file_get_basename(file);
    gboolean stalled = g_strcmp0(name, "stall-remote-probe") == 0;
    g_free(name);
    if (!stalled)
        return query(file, attrs, flags, cancel, error);

    char *started = g_build_filename(g_getenv("VB_FM_REMOTE_FIXTURE"), "probe-started", NULL);
    g_file_set_contents(started, "", 0, NULL);
    g_free(started);
    GPollFD notify;
    if (g_cancellable_make_pollfd(cancel, &notify)) {
        g_poll(&notify, 1, 2000);
        g_cancellable_release_fd(cancel);
    } else {
        poll(NULL, 0, 2000);
    }
    if (!g_cancellable_set_error_if_cancelled(cancel, error))
        g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT, "Fixture timed out");
    return NULL;
}

gboolean g_file_copy(GFile *source, GFile *dest, GFileCopyFlags flags, GCancellable *cancel,
                     GFileProgressCallback progress, gpointer data, GError **error)
{
    gboolean (*copy)(GFile *, GFile *, GFileCopyFlags, GCancellable *,
                     GFileProgressCallback, gpointer, GError **)
        = dlsym(RTLD_NEXT, "g_file_copy");
    char *name = g_file_get_basename(source);
    gboolean fail = g_strcmp0(name, "fail-copy") == 0;
    g_free(name);
    if (fail) {
        g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_FAILED, "Injected transfer failure");
        return FALSE;
    }
    return copy(source, dest, flags, cancel, progress, data, error);
}

gboolean g_file_move(GFile *source, GFile *dest, GFileCopyFlags flags, GCancellable *cancel,
                     GFileProgressCallback progress, gpointer data, GError **error)
{
    gboolean (*move)(GFile *, GFile *, GFileCopyFlags, GCancellable *,
                     GFileProgressCallback, gpointer, GError **)
        = dlsym(RTLD_NEXT, "g_file_move");
    char *source_name = g_file_get_basename(source);
    char *dest_name = g_file_get_basename(dest);
    gboolean fail = g_strcmp0(source_name, "incoming") == 0
        && g_strcmp0(dest_name, "fail-publish") == 0;
    g_free(source_name);
    g_free(dest_name);
    if (fail) {
        g_set_error_literal(error, G_IO_ERROR, G_IO_ERROR_FAILED, "Injected rename failure");
        return FALSE;
    }
    return move(source, dest, flags, cancel, progress, data, error);
}
