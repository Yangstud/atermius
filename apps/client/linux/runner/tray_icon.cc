// Run with G_MESSAGES_DEBUG=atermius to see why an icon does not appear.
#define G_LOG_DOMAIN "atermius"

#include "tray_icon.h"

#include <gdk-pixbuf/gdk-pixbuf.h>
#include <unistd.h>

#include <initializer_list>
#include <memory>
#include <utility>

namespace {

constexpr char kTitle[] = "Atermius";
// Shown where the application's own picture cannot be loaded.
constexpr char kFallbackIconName[] = "utilities-terminal";

constexpr char kWatcherName[] = "org.kde.StatusNotifierWatcher";
constexpr char kWatcherPath[] = "/StatusNotifierWatcher";
constexpr char kWatcherInterface[] = "org.kde.StatusNotifierWatcher";
constexpr char kItemPath[] = "/StatusNotifierItem";
constexpr char kItemInterface[] = "org.kde.StatusNotifierItem";
constexpr char kMenuPath[] = "/MenuBar";
constexpr char kMenuInterface[] = "com.canonical.dbusmenu";
constexpr char kPropertiesInterface[] = "org.freedesktop.DBus.Properties";

constexpr gint kRootItem = 0;
constexpr gint kOpenItem = 1;
constexpr gint kQuitItem = 2;

// A watcher that does not answer within this time displays nothing.
constexpr gint kWatcherTimeoutMs = 5000;

constexpr char kIntrospection[] = R"xml(<node>
  <interface name="org.kde.StatusNotifierItem">
    <property name="Category" type="s" access="read"/>
    <property name="Id" type="s" access="read"/>
    <property name="Title" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="WindowId" type="i" access="read"/>
    <property name="IconName" type="s" access="read"/>
    <property name="IconPixmap" type="a(iiay)" access="read"/>
    <property name="OverlayIconName" type="s" access="read"/>
    <property name="OverlayIconPixmap" type="a(iiay)" access="read"/>
    <property name="AttentionIconName" type="s" access="read"/>
    <property name="AttentionIconPixmap" type="a(iiay)" access="read"/>
    <property name="AttentionMovieName" type="s" access="read"/>
    <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
    <property name="ItemIsMenu" type="b" access="read"/>
    <property name="Menu" type="o" access="read"/>
    <method name="ContextMenu">
      <arg name="x" type="i" direction="in"/>
      <arg name="y" type="i" direction="in"/>
    </method>
    <method name="Activate">
      <arg name="x" type="i" direction="in"/>
      <arg name="y" type="i" direction="in"/>
    </method>
    <method name="SecondaryActivate">
      <arg name="x" type="i" direction="in"/>
      <arg name="y" type="i" direction="in"/>
    </method>
    <method name="Scroll">
      <arg name="delta" type="i" direction="in"/>
      <arg name="orientation" type="s" direction="in"/>
    </method>
    <method name="ProvideXdgActivationToken">
      <arg name="token" type="s" direction="in"/>
    </method>
    <signal name="NewTitle"/>
    <signal name="NewIcon"/>
    <signal name="NewAttentionIcon"/>
    <signal name="NewOverlayIcon"/>
    <signal name="NewToolTip"/>
    <signal name="NewStatus">
      <arg name="status" type="s"/>
    </signal>
  </interface>
  <interface name="com.canonical.dbusmenu">
    <property name="Version" type="u" access="read"/>
    <property name="TextDirection" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="IconThemePath" type="as" access="read"/>
    <method name="GetLayout">
      <arg name="parentId" type="i" direction="in"/>
      <arg name="recursionDepth" type="i" direction="in"/>
      <arg name="propertyNames" type="as" direction="in"/>
      <arg name="revision" type="u" direction="out"/>
      <arg name="layout" type="(ia{sv}av)" direction="out"/>
    </method>
    <method name="GetGroupProperties">
      <arg name="ids" type="ai" direction="in"/>
      <arg name="propertyNames" type="as" direction="in"/>
      <arg name="properties" type="a(ia{sv})" direction="out"/>
    </method>
    <method name="GetProperty">
      <arg name="id" type="i" direction="in"/>
      <arg name="name" type="s" direction="in"/>
      <arg name="value" type="v" direction="out"/>
    </method>
    <method name="Event">
      <arg name="id" type="i" direction="in"/>
      <arg name="eventId" type="s" direction="in"/>
      <arg name="data" type="v" direction="in"/>
      <arg name="timestamp" type="u" direction="in"/>
    </method>
    <method name="EventGroup">
      <arg name="events" type="a(isvu)" direction="in"/>
      <arg name="idErrors" type="ai" direction="out"/>
    </method>
    <method name="AboutToShow">
      <arg name="id" type="i" direction="in"/>
      <arg name="needUpdate" type="b" direction="out"/>
    </method>
    <method name="AboutToShowGroup">
      <arg name="ids" type="ai" direction="in"/>
      <arg name="updatesNeeded" type="ai" direction="out"/>
      <arg name="idErrors" type="ai" direction="out"/>
    </method>
    <signal name="ItemsPropertiesUpdated">
      <arg name="updatedProps" type="a(ia{sv})"/>
      <arg name="removedProps" type="a(ias)"/>
    </signal>
    <signal name="LayoutUpdated">
      <arg name="revision" type="u"/>
      <arg name="parent" type="i"/>
    </signal>
    <signal name="ItemActivationRequested">
      <arg name="id" type="i"/>
      <arg name="timestamp" type="u"/>
    </signal>
  </interface>
</node>)xml";

// The picture the bundle ships next to the executable (data/app_icon.png),
// empty when it is not there.
std::string BundleIconPath() {
  g_autofree gchar* executable = g_file_read_link("/proc/self/exe", nullptr);
  if (!executable)
    return std::string();
  g_autofree gchar* directory = g_path_get_dirname(executable);
  g_autofree gchar* path =
      g_build_filename(directory, "data", "app_icon.png", nullptr);
  return g_file_test(path, G_FILE_TEST_IS_REGULAR) ? std::string(path)
                                                   : std::string();
}

// A menu label as dbusmenu wants it: an underscore there marks the access
// key, a doubled one stands for itself.
std::string MenuLabel(const std::string& text) {
  std::string label;
  for (const char c : text) {
    label += c;
    if (c == '_')
      label += c;
  }
  return label;
}

bool IsMenuItem(gint id) {
  return id == kRootItem || id == kOpenItem || id == kQuitItem;
}

GVariant* NoPixmaps() {
  return g_variant_new_array(G_VARIANT_TYPE("(iiay)"), nullptr, 0);
}

GVariant* NoIds() {
  return g_variant_new_array(G_VARIANT_TYPE_INT32, nullptr, 0);
}

struct Notice {
  std::string title;
  std::string body;
  std::string icon;
};

// Sent on the application's own bus connection, which lasts as long as the
// process: a notification may be dropped when its sender leaves the bus.
void OnNoticeBus(GObject* source, GAsyncResult* result, gpointer user_data) {
  std::unique_ptr<Notice> notice(static_cast<Notice*>(user_data));
  g_autoptr(GDBusConnection) bus = g_bus_get_finish(result, nullptr);
  if (!bus)
    return;
  GVariantBuilder actions;
  GVariantBuilder hints;
  g_variant_builder_init(&actions, G_VARIANT_TYPE("as"));
  g_variant_builder_init(&hints, G_VARIANT_TYPE("a{sv}"));
  // Names the application where a desktop entry of that name is installed.
  g_variant_builder_add(&hints, "{sv}", "desktop-entry",
                        g_variant_new_string(APPLICATION_ID));
  // Best effort: no notification service, no notice.
  g_dbus_connection_call(
      bus, "org.freedesktop.Notifications", "/org/freedesktop/Notifications",
      "org.freedesktop.Notifications", "Notify",
      g_variant_new("(susssasa{sv}i)", kTitle, static_cast<guint32>(0),
                    notice->icon.c_str(), notice->title.c_str(),
                    notice->body.c_str(), &actions, &hints,
                    static_cast<gint32>(-1)),
      nullptr, G_DBUS_CALL_FLAGS_NONE, -1, nullptr, nullptr, nullptr);
}

}  // namespace

TrayIcon::TrayIcon(std::function<void(Action)> on_action,
                   std::function<void(const std::string&)> on_activation_token)
    : on_action_(std::move(on_action)),
      on_activation_token_(std::move(on_activation_token)),
      icon_path_(BundleIconPath()) {}

TrayIcon::~TrayIcon() {
  Remove();
  g_clear_pointer(&icon_pixmap_, g_variant_unref);
  g_clear_pointer(&node_info_, g_dbus_node_info_unref);
}

void TrayIcon::Show(const std::string& tooltip, const std::string& open_label,
                    const std::string& quit_label,
                    const std::string& notice_title, const std::string& notice,
                    std::function<void(bool)> done) {
  tooltip_ = tooltip;
  open_label_ = open_label;
  quit_label_ = quit_label;
  if (state_ == State::kShown) {
    EmitTexts();
    Notify(notice_title, notice);
    done(true);
    return;
  }
  // The notice goes out once the icon it speaks of is there.
  notice_title_ = notice_title;
  notice_ = notice;
  waiting_.push_back(std::move(done));
  if (state_ != State::kIdle)
    return;
  g_autofree gchar* address =
      g_dbus_address_get_for_bus_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  if (!address) {
    g_debug("tray: no session bus");
    Finish(false);
    return;
  }
  state_ = State::kConnecting;
  cancellable_ = g_cancellable_new();
  g_dbus_connection_new_for_address(
      address,
      static_cast<GDBusConnectionFlags>(
          G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
          G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION),
      nullptr, cancellable_, OnConnected, this);
}

void TrayIcon::Remove() {
  if (cancellable_) {
    g_cancellable_cancel(cancellable_);
    g_clear_object(&cancellable_);
  }
  if (watcher_watch_) {
    g_bus_unwatch_name(watcher_watch_);
    watcher_watch_ = 0;
  }
  if (connection_) {
    if (host_signal_) {
      g_dbus_connection_signal_unsubscribe(connection_, host_signal_);
      host_signal_ = 0;
    }
    if (item_object_) {
      g_dbus_connection_unregister_object(connection_, item_object_);
      item_object_ = 0;
    }
    if (menu_object_) {
      g_dbus_connection_unregister_object(connection_, menu_object_);
      menu_object_ = 0;
    }
    if (name_owner_) {
      g_bus_unown_name(name_owner_);
      name_owner_ = 0;
    }
    if (closed_handler_) {
      g_signal_handler_disconnect(connection_, closed_handler_);
      closed_handler_ = 0;
    }
    // With the connection the icon's names leave the bus, which is what
    // every watcher and host takes an icon away for.
    g_dbus_connection_close(connection_, nullptr, nullptr, nullptr);
    g_clear_object(&connection_);
  }
  state_ = State::kIdle;
  service_.clear();
  std::vector<std::function<void(bool)>> waiting;
  waiting.swap(waiting_);
  for (const auto& done : waiting)
    done(false);
}

bool TrayIcon::Export() {
  if (!node_info_)
    node_info_ = g_dbus_node_info_new_for_xml(kIntrospection, nullptr);
  if (!node_info_)
    return false;
  static const GDBusInterfaceVTable vtable = {OnMethodCall, OnGetProperty,
                                              nullptr};
  item_object_ = g_dbus_connection_register_object(
      connection_, kItemPath,
      g_dbus_node_info_lookup_interface(node_info_, kItemInterface), &vtable,
      this, nullptr, nullptr);
  menu_object_ = g_dbus_connection_register_object(
      connection_, kMenuPath,
      g_dbus_node_info_lookup_interface(node_info_, kMenuInterface), &vtable,
      this, nullptr, nullptr);
  return item_object_ != 0 && menu_object_ != 0;
}

// static
void TrayIcon::OnConnected(GObject* source, GAsyncResult* result,
                           gpointer user_data) {
  g_autoptr(GError) error = nullptr;
  GDBusConnection* connection =
      g_dbus_connection_new_for_address_finish(result, &error);
  // Cancelled: the icon was removed meanwhile and may not exist any more.
  if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED))
    return;
  auto* self = static_cast<TrayIcon*>(user_data);
  if (!connection) {
    g_debug("tray: no session bus: %s", error->message);
    self->Finish(false);
    return;
  }
  self->connection_ = connection;
  // Losing the icon's connection must never end the application.
  g_dbus_connection_set_exit_on_close(connection, FALSE);
  self->closed_handler_ =
      g_signal_connect(connection, "closed", G_CALLBACK(OnClosed), self);
  if (!self->Export()) {
    g_debug("tray: could not export the item");
    self->Finish(false);
    return;
  }
  self->state_ = State::kNaming;
  g_autofree gchar* name =
      g_strdup_printf("org.kde.StatusNotifierItem-%d-%u",
                      static_cast<int>(getpid()), ++self->serial_);
  self->name_owner_ = g_bus_own_name_on_connection(
      connection, name, G_BUS_NAME_OWNER_FLAGS_DO_NOT_QUEUE, OnNameAcquired,
      OnNameLost, self, nullptr);
}

// static
void TrayIcon::OnClosed(GDBusConnection* connection, gboolean peer_vanished,
                        GError* error, gpointer user_data) {
  // The session bus went away under a shown icon. While registering, the
  // call under way fails and reports that instead.
  static_cast<TrayIcon*>(user_data)->Lost();
}

// static
void TrayIcon::OnNameAcquired(GDBusConnection* connection, const gchar* name,
                              gpointer user_data) {
  auto* self = static_cast<TrayIcon*>(user_data);
  if (self->state_ != State::kNaming)
    return;
  self->service_ = name;
  self->CheckHost();
}

// static
void TrayIcon::OnNameLost(GDBusConnection* connection, const gchar* name,
                          gpointer user_data) {
  auto* self = static_cast<TrayIcon*>(user_data);
  if (self->state_ != State::kNaming)
    return;
  // The name cannot be owned (a sandbox may forbid it). A watcher takes the
  // connection's own name just as well.
  const gchar* unique = g_dbus_connection_get_unique_name(self->connection_);
  self->service_ = unique ? unique : "";
  self->CheckHost();
}

// Asks the watcher whether anything displays icons at all. An icon nobody
// displays would leave a hidden window with no way back to it.
void TrayIcon::CheckHost() {
  if (state_ == State::kNaming)
    state_ = State::kChecking;
  g_dbus_connection_call(
      connection_, kWatcherName, kWatcherPath, kPropertiesInterface, "Get",
      g_variant_new("(ss)", kWatcherInterface,
                    "IsStatusNotifierHostRegistered"),
      G_VARIANT_TYPE("(v)"), G_DBUS_CALL_FLAGS_NO_AUTO_START, kWatcherTimeoutMs,
      cancellable_, OnHostChecked, this);
}

// static
void TrayIcon::OnHostChecked(GObject* source, GAsyncResult* result,
                             gpointer user_data) {
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source), result, &error);
  if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED))
    return;
  auto* self = static_cast<TrayIcon*>(user_data);
  gboolean hosted = FALSE;
  if (reply) {
    g_autoptr(GVariant) value = nullptr;
    g_variant_get(reply, "(v)", &value);
    hosted = g_variant_is_of_type(value, G_VARIANT_TYPE_BOOLEAN) &&
             g_variant_get_boolean(value);
  }
  if (self->state_ == State::kShown) {
    // Asked again because a host left.
    if (!hosted)
      self->Lost();
    return;
  }
  if (self->state_ != State::kChecking)
    return;
  if (!hosted || self->service_.empty()) {
    g_debug("tray: nothing displays status icons here: %s",
            error ? error->message : "no StatusNotifierHost is registered");
    self->Finish(false);
    return;
  }
  self->state_ = State::kRegistering;
  g_dbus_connection_call(
      self->connection_, kWatcherName, kWatcherPath, kWatcherInterface,
      "RegisterStatusNotifierItem",
      g_variant_new("(s)", self->service_.c_str()), nullptr,
      G_DBUS_CALL_FLAGS_NO_AUTO_START, kWatcherTimeoutMs, self->cancellable_,
      OnRegistered, self);
}

// static
void TrayIcon::OnRegistered(GObject* source, GAsyncResult* result,
                            gpointer user_data) {
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source), result, &error);
  if (g_error_matches(error, G_IO_ERROR, G_IO_ERROR_CANCELLED))
    return;
  auto* self = static_cast<TrayIcon*>(user_data);
  if (self->state_ != State::kRegistering)
    return;
  if (reply)
    g_debug("tray: registered as %s", self->service_.c_str());
  else
    g_debug("tray: the watcher refused the item: %s", error->message);
  self->Finish(reply != nullptr);
}

void TrayIcon::Finish(bool shown) {
  if (!shown) {
    // Takes everything off the bus again and answers with false.
    Remove();
    return;
  }
  state_ = State::kShown;
  // From here on the icon is the only way back to a hidden window: watch
  // what displays it.
  watcher_watch_ = g_bus_watch_name_on_connection(
      connection_, kWatcherName, G_BUS_NAME_WATCHER_FLAGS_NONE, nullptr,
      OnWatcherVanished, this, nullptr);
  host_signal_ = g_dbus_connection_signal_subscribe(
      connection_, kWatcherName, kWatcherInterface,
      "StatusNotifierHostUnregistered", kWatcherPath, nullptr,
      G_DBUS_SIGNAL_FLAGS_NONE, OnHostUnregistered, this, nullptr);
  Notify(notice_title_, notice_);
  std::vector<std::function<void(bool)>> waiting;
  waiting.swap(waiting_);
  for (const auto& done : waiting)
    done(true);
}

void TrayIcon::Lost() {
  if (state_ != State::kShown)
    return;
  g_debug("tray: what displayed the icon is gone");
  Remove();
  on_action_(Action::kLost);
}

// static
void TrayIcon::OnWatcherVanished(GDBusConnection* connection,
                                 const gchar* name, gpointer user_data) {
  static_cast<TrayIcon*>(user_data)->Lost();
}

// static
void TrayIcon::OnHostUnregistered(GDBusConnection* connection,
                                  const gchar* sender, const gchar* path,
                                  const gchar* interface, const gchar* signal,
                                  GVariant* parameters, gpointer user_data) {
  // One host of several may have left: the watcher knows whether any is left.
  auto* self = static_cast<TrayIcon*>(user_data);
  if (self->state_ == State::kShown)
    self->CheckHost();
}

void TrayIcon::EmitTexts() {
  g_dbus_connection_emit_signal(connection_, nullptr, kItemPath,
                                kItemInterface, "NewToolTip", nullptr, nullptr);
  GVariantBuilder updated;
  g_variant_builder_init(&updated, G_VARIANT_TYPE("a(ia{sv})"));
  for (const gint id : {kOpenItem, kQuitItem}) {
    g_variant_builder_add(&updated, "(i@a{sv})", id, MenuItemProperties(id));
  }
  g_dbus_connection_emit_signal(
      connection_, nullptr, kMenuPath, kMenuInterface, "ItemsPropertiesUpdated",
      g_variant_new("(a(ia{sv})@a(ias))", &updated,
                    g_variant_new_array(G_VARIANT_TYPE("(ias)"), nullptr, 0)),
      nullptr);
  g_dbus_connection_emit_signal(
      connection_, nullptr, kMenuPath, kMenuInterface, "LayoutUpdated",
      g_variant_new("(ui)", ++menu_revision_, kRootItem), nullptr);
}

void TrayIcon::Notify(const std::string& title, const std::string& body) {
  if (body.empty())
    return;
  g_bus_get(G_BUS_TYPE_SESSION, nullptr, OnNoticeBus,
            new Notice{title.empty() ? kTitle : title, body, icon_path_});
}

// The application's picture in the sizes panels ask for, as the ARGB32 bytes
// in network order the protocol wants. Empty when it cannot be loaded.
GVariant* TrayIcon::IconPixmap() {
  if (!icon_pixmap_) {
    GVariantBuilder frames;
    g_variant_builder_init(&frames, G_VARIANT_TYPE("a(iiay)"));
    g_autoptr(GdkPixbuf) source =
        icon_path_.empty()
            ? nullptr
            : gdk_pixbuf_new_from_file(icon_path_.c_str(), nullptr);
    if (source) {
      for (const int size : {16, 22, 24, 32, 48, 64}) {
        g_autoptr(GdkPixbuf) scaled =
            gdk_pixbuf_scale_simple(source, size, size, GDK_INTERP_BILINEAR);
        g_autoptr(GdkPixbuf) frame =
            scaled ? gdk_pixbuf_add_alpha(scaled, FALSE, 0, 0, 0) : nullptr;
        if (!frame)
          continue;
        const guchar* pixels = gdk_pixbuf_read_pixels(frame);
        const int stride = gdk_pixbuf_get_rowstride(frame);
        std::vector<guint8> argb;
        argb.reserve(static_cast<size_t>(size) * size * 4);
        for (int y = 0; y < size; y++) {
          const guchar* rgba = pixels + static_cast<size_t>(y) * stride;
          for (int x = 0; x < size; x++, rgba += 4) {
            argb.push_back(rgba[3]);
            argb.push_back(rgba[0]);
            argb.push_back(rgba[1]);
            argb.push_back(rgba[2]);
          }
        }
        g_variant_builder_add(
            &frames, "(ii@ay)", size, size,
            g_variant_new_fixed_array(G_VARIANT_TYPE_BYTE, argb.data(),
                                      argb.size(), 1));
      }
    }
    icon_pixmap_ = g_variant_ref_sink(g_variant_builder_end(&frames));
  }
  return g_variant_ref(icon_pixmap_);
}

GVariant* TrayIcon::ItemProperty(const gchar* name) {
  if (g_str_equal(name, "Category"))
    return g_variant_new_string("ApplicationStatus");
  if (g_str_equal(name, "Id"))
    return g_variant_new_string(APPLICATION_ID);
  if (g_str_equal(name, "Title"))
    return g_variant_new_string(kTitle);
  if (g_str_equal(name, "Status"))
    return g_variant_new_string("Active");
  if (g_str_equal(name, "WindowId"))
    return g_variant_new_int32(0);
  if (g_str_equal(name, "IconPixmap"))
    return IconPixmap();
  if (g_str_equal(name, "IconName")) {
    // A host prefers a name it finds in the icon theme to the picture, so
    // there is a name only where there is no picture.
    g_autoptr(GVariant) pixmap = IconPixmap();
    return g_variant_new_string(
        g_variant_n_children(pixmap) > 0 ? "" : kFallbackIconName);
  }
  if (g_str_equal(name, "OverlayIconName") ||
      g_str_equal(name, "AttentionIconName") ||
      g_str_equal(name, "AttentionMovieName")) {
    return g_variant_new_string("");
  }
  if (g_str_equal(name, "OverlayIconPixmap") ||
      g_str_equal(name, "AttentionIconPixmap")) {
    return NoPixmaps();
  }
  if (g_str_equal(name, "ToolTip")) {
    return g_variant_new("(s@a(iiay)ss)", "", NoPixmaps(), tooltip_.c_str(),
                         "");
  }
  if (g_str_equal(name, "ItemIsMenu"))
    return g_variant_new_boolean(FALSE);
  if (g_str_equal(name, "Menu"))
    return g_variant_new_object_path(kMenuPath);
  return nullptr;
}

GVariant* TrayIcon::MenuProperty(const gchar* name) {
  if (g_str_equal(name, "Version"))
    return g_variant_new_uint32(3);
  if (g_str_equal(name, "TextDirection"))
    return g_variant_new_string("ltr");
  if (g_str_equal(name, "Status"))
    return g_variant_new_string("normal");
  if (g_str_equal(name, "IconThemePath"))
    return g_variant_new_strv(nullptr, 0);
  return nullptr;
}

GVariant* TrayIcon::MenuItemProperties(gint id) {
  GVariantBuilder properties;
  g_variant_builder_init(&properties, G_VARIANT_TYPE("a{sv}"));
  if (id == kRootItem) {
    g_variant_builder_add(&properties, "{sv}", "children-display",
                          g_variant_new_string("submenu"));
  } else {
    const std::string label =
        MenuLabel(id == kOpenItem ? open_label_ : quit_label_);
    g_variant_builder_add(&properties, "{sv}", "label",
                          g_variant_new_string(label.c_str()));
    g_variant_builder_add(&properties, "{sv}", "enabled",
                          g_variant_new_boolean(TRUE));
    g_variant_builder_add(&properties, "{sv}", "visible",
                          g_variant_new_boolean(TRUE));
  }
  return g_variant_builder_end(&properties);
}

// One item with its children down to |depth| levels (-1: all of them).
GVariant* TrayIcon::MenuItem(gint id, gint depth) {
  GVariantBuilder children;
  g_variant_builder_init(&children, G_VARIANT_TYPE("av"));
  if (id == kRootItem && depth != 0) {
    for (const gint child : {kOpenItem, kQuitItem}) {
      g_variant_builder_add(&children, "v", MenuItem(child, depth - 1));
    }
  }
  return g_variant_new("(i@a{sv}av)", id, MenuItemProperties(id), &children);
}

void TrayIcon::ItemCall(const gchar* method, GVariant* parameters,
                        GDBusMethodInvocation* invocation) {
  if (g_str_equal(method, "ProvideXdgActivationToken")) {
    const gchar* token = nullptr;
    g_variant_get(parameters, "(&s)", &token);
    const std::string value = token ? token : "";
    g_dbus_method_invocation_return_value(invocation, nullptr);
    on_activation_token_(value);
    return;
  }
  // The menu is the dbusmenu one and the host draws it. A host that asks the
  // item itself for a menu cannot show that one: opening the window is what
  // still lets the user reach the application there.
  const bool open = g_str_equal(method, "Activate") ||
                    g_str_equal(method, "SecondaryActivate") ||
                    g_str_equal(method, "ContextMenu");
  g_dbus_method_invocation_return_value(invocation, nullptr);
  if (open)
    on_action_(Action::kOpen);
}

void TrayIcon::MenuCall(const gchar* method, GVariant* parameters,
                        GDBusMethodInvocation* invocation) {
  if (g_str_equal(method, "GetLayout")) {
    gint parent = kRootItem;
    gint depth = -1;
    g_variant_get_child(parameters, 0, "i", &parent);
    g_variant_get_child(parameters, 1, "i", &depth);
    if (!IsMenuItem(parent)) {
      g_dbus_method_invocation_return_error(
          invocation, G_DBUS_ERROR, G_DBUS_ERROR_INVALID_ARGS,
          "No menu item %d", parent);
      return;
    }
    g_dbus_method_invocation_return_value(
        invocation, g_variant_new("(u@(ia{sv}av))", menu_revision_,
                                  MenuItem(parent, depth)));
  } else if (g_str_equal(method, "GetGroupProperties")) {
    g_autoptr(GVariant) ids = g_variant_get_child_value(parameters, 0);
    gsize count = 0;
    const gint32* wanted = static_cast<const gint32*>(
        g_variant_get_fixed_array(ids, &count, sizeof(gint32)));
    GVariantBuilder items;
    g_variant_builder_init(&items, G_VARIANT_TYPE("a(ia{sv})"));
    for (const gint id : {kRootItem, kOpenItem, kQuitItem}) {
      // No ids at all asks for every item.
      bool want = count == 0;
      for (gsize i = 0; i < count; i++)
        want = want || wanted[i] == id;
      if (want) {
        g_variant_builder_add(&items, "(i@a{sv})", id, MenuItemProperties(id));
      }
    }
    g_dbus_method_invocation_return_value(
        invocation, g_variant_new("(a(ia{sv}))", &items));
  } else if (g_str_equal(method, "GetProperty")) {
    gint id = -1;
    const gchar* name = nullptr;
    g_variant_get(parameters, "(i&s)", &id, &name);
    g_autoptr(GVariant) properties =
        IsMenuItem(id) ? g_variant_ref_sink(MenuItemProperties(id)) : nullptr;
    g_autoptr(GVariant) value =
        properties ? g_variant_lookup_value(properties, name, nullptr)
                   : nullptr;
    if (!value) {
      g_dbus_method_invocation_return_error(
          invocation, G_DBUS_ERROR, G_DBUS_ERROR_INVALID_ARGS,
          "No property %s on menu item %d", name, id);
      return;
    }
    g_dbus_method_invocation_return_value(invocation,
                                          g_variant_new("(v)", value));
  } else if (g_str_equal(method, "Event")) {
    gint id = -1;
    g_autofree gchar* event = nullptr;
    g_variant_get_child(parameters, 0, "i", &id);
    g_variant_get_child(parameters, 1, "s", &event);
    g_dbus_method_invocation_return_value(invocation, nullptr);
    MenuEvent(id, event);
  } else if (g_str_equal(method, "EventGroup")) {
    gint clicked = -1;
    g_autoptr(GVariant) events = g_variant_get_child_value(parameters, 0);
    GVariantIter iter;
    g_variant_iter_init(&iter, events);
    gint id = -1;
    const gchar* event = nullptr;
    GVariant* data = nullptr;
    guint32 timestamp = 0;
    while (g_variant_iter_loop(&iter, "(i&svu)", &id, &event, &data,
                               &timestamp)) {
      if (clicked < 0 && g_str_equal(event, "clicked"))
        clicked = id;
    }
    g_dbus_method_invocation_return_value(invocation,
                                          g_variant_new("(@ai)", NoIds()));
    if (clicked >= 0)
      MenuEvent(clicked, "clicked");
  } else if (g_str_equal(method, "AboutToShow")) {
    // The menu never changes on being opened.
    g_dbus_method_invocation_return_value(invocation,
                                          g_variant_new("(b)", FALSE));
  } else if (g_str_equal(method, "AboutToShowGroup")) {
    g_dbus_method_invocation_return_value(
        invocation, g_variant_new("(@ai@ai)", NoIds(), NoIds()));
  } else {
    g_dbus_method_invocation_return_error(
        invocation, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_METHOD,
        "No method %s", method);
  }
}

void TrayIcon::MenuEvent(gint id, const gchar* event) {
  if (!g_str_equal(event, "clicked"))
    return;
  if (id == kOpenItem)
    on_action_(Action::kOpen);
  else if (id == kQuitItem)
    on_action_(Action::kQuit);
}

// static
void TrayIcon::OnMethodCall(GDBusConnection* connection, const gchar* sender,
                            const gchar* path, const gchar* interface,
                            const gchar* method, GVariant* parameters,
                            GDBusMethodInvocation* invocation,
                            gpointer user_data) {
  auto* self = static_cast<TrayIcon*>(user_data);
  if (g_str_equal(interface, kItemInterface))
    self->ItemCall(method, parameters, invocation);
  else
    self->MenuCall(method, parameters, invocation);
}

// static
GVariant* TrayIcon::OnGetProperty(GDBusConnection* connection,
                                  const gchar* sender, const gchar* path,
                                  const gchar* interface,
                                  const gchar* property, GError** error,
                                  gpointer user_data) {
  auto* self = static_cast<TrayIcon*>(user_data);
  GVariant* value = g_str_equal(interface, kItemInterface)
                        ? self->ItemProperty(property)
                        : self->MenuProperty(property);
  if (!value) {
    g_set_error(error, G_DBUS_ERROR, G_DBUS_ERROR_UNKNOWN_PROPERTY,
                "No property %s", property);
  }
  return value;
}
