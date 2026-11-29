#ifndef RUNNER_TRAY_ICON_H_
#define RUNNER_TRAY_ICON_H_

#include <gio/gio.h>

#include <functional>
#include <string>
#include <vector>

// The application's icon in the desktop's status area while its window is
// hidden and it keeps running in the background (MCP keeps listening after
// the window was closed). Clicking it opens the window again; its menu offers
// Open and Quit.
//
// Linux has no notification area of its own. The icon is an
// org.kde.StatusNotifierItem on the session bus with a com.canonical.dbusmenu
// menu, which KDE Plasma, GNOME with the AppIndicator extension, Xfce,
// Cinnamon and most bars display. Where nothing displays such items Show()
// reports false, and the window must then stay reachable some other way.
//
// The icon has a bus connection of its own, open only while it is wanted:
// some hosts keep an item until its connection ends, whatever else it does.
class TrayIcon {
 public:
  enum class Action {
    kOpen,
    kQuit,
    // Whatever displayed the icon is gone; the icon is already removed.
    kLost,
  };

  // |on_activation_token| receives the token a Wayland compositor hands out
  // with a click, right before the kOpen that click stands for.
  TrayIcon(std::function<void(Action)> on_action,
           std::function<void(const std::string&)> on_activation_token);
  ~TrayIcon();

  TrayIcon(const TrayIcon&) = delete;
  TrayIcon& operator=(const TrayIcon&) = delete;

  // Adds the icon, or updates its texts when it is already shown. A non-empty
  // |notice| is shown once as a desktop notification. |done| receives false
  // when nothing displays the icon; nothing is left on the bus then. Unless
  // the icon is already shown, |done| is called later from the main loop.
  void Show(const std::string& tooltip, const std::string& open_label,
            const std::string& quit_label, const std::string& notice_title,
            const std::string& notice, std::function<void(bool)> done);

  // Takes the icon away. A Show() still under way is answered with false.
  void Remove();

 private:
  enum class State {
    kIdle,
    kConnecting,
    kNaming,
    kChecking,
    kRegistering,
    kShown,
  };

  bool Export();
  void CheckHost();
  void Finish(bool shown);
  void Lost();
  void EmitTexts();
  void Notify(const std::string& title, const std::string& body);

  GVariant* IconPixmap();
  GVariant* ItemProperty(const gchar* name);
  GVariant* MenuProperty(const gchar* name);
  GVariant* MenuItemProperties(gint id);
  GVariant* MenuItem(gint id, gint depth);
  void ItemCall(const gchar* method, GVariant* parameters,
                GDBusMethodInvocation* invocation);
  void MenuCall(const gchar* method, GVariant* parameters,
                GDBusMethodInvocation* invocation);
  void MenuEvent(gint id, const gchar* event);

  static void OnConnected(GObject* source, GAsyncResult* result,
                          gpointer user_data);
  static void OnClosed(GDBusConnection* connection, gboolean peer_vanished,
                       GError* error, gpointer user_data);
  static void OnNameAcquired(GDBusConnection* connection, const gchar* name,
                             gpointer user_data);
  static void OnNameLost(GDBusConnection* connection, const gchar* name,
                         gpointer user_data);
  static void OnHostChecked(GObject* source, GAsyncResult* result,
                            gpointer user_data);
  static void OnRegistered(GObject* source, GAsyncResult* result,
                           gpointer user_data);
  static void OnWatcherVanished(GDBusConnection* connection, const gchar* name,
                                gpointer user_data);
  static void OnHostUnregistered(GDBusConnection* connection,
                                 const gchar* sender, const gchar* path,
                                 const gchar* interface, const gchar* signal,
                                 GVariant* parameters, gpointer user_data);
  static void OnMethodCall(GDBusConnection* connection, const gchar* sender,
                           const gchar* path, const gchar* interface,
                           const gchar* method, GVariant* parameters,
                           GDBusMethodInvocation* invocation,
                           gpointer user_data);
  static GVariant* OnGetProperty(GDBusConnection* connection,
                                 const gchar* sender, const gchar* path,
                                 const gchar* interface, const gchar* property,
                                 GError** error, gpointer user_data);

  std::function<void(Action)> on_action_;
  std::function<void(const std::string&)> on_activation_token_;
  State state_ = State::kIdle;
  GDBusNodeInfo* node_info_ = nullptr;
  GDBusConnection* connection_ = nullptr;
  // Cancels the registration under way and the checks of a shown icon.
  GCancellable* cancellable_ = nullptr;
  gulong closed_handler_ = 0;
  guint item_object_ = 0;
  guint menu_object_ = 0;
  guint name_owner_ = 0;
  guint watcher_watch_ = 0;
  guint host_signal_ = 0;
  // Counts registrations: each one has a bus name of its own.
  guint serial_ = 0;
  // What the watcher knows this icon as: its well-known name, or the
  // connection's unique name where that name could not be owned.
  std::string service_;
  std::vector<std::function<void(bool)>> waiting_;
  std::string tooltip_;
  std::string open_label_;
  std::string quit_label_;
  std::string notice_title_;
  std::string notice_;
  std::string icon_path_;
  GVariant* icon_pixmap_ = nullptr;
  guint32 menu_revision_ = 1;
};

#endif  // RUNNER_TRAY_ICON_H_
