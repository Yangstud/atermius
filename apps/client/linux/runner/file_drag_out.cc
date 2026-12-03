// Run with G_MESSAGES_DEBUG=atermius to follow the drags.
#define G_LOG_DOMAIN "atermius"

#include "file_drag_out.h"

#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include <cstring>

namespace {

constexpr char kChannelName[] = "atermius/file_drag_out";
constexpr guint kUriListInfo = 1;
// At most what Dart offers in one drag.
constexpr guint kMaxPaths = 64;
// How often a running drag checks whether it is back over this window, and
// a grab handed back to the view whether the button is still held.
constexpr guint kWatchMilliseconds = 30;
// Where the view's drag is released: far from any drop target.
constexpr gdouble kNowhere = -100000;

GtkWidget* FindEventBox(GtkWidget* widget) {
  if (GTK_IS_EVENT_BOX(widget)) return widget;
  if (!GTK_IS_CONTAINER(widget)) return nullptr;
  GList* children = gtk_container_get_children(GTK_CONTAINER(widget));
  GtkWidget* found = nullptr;
  for (GList* child = children; child && !found; child = child->next) {
    found = FindEventBox(GTK_WIDGET(child->data));
  }
  g_list_free(children);
  return found;
}

// Holds a drag for an asynchronous reply without keeping it alive.
struct ProduceReply {
  std::weak_ptr<void> drag;
  bool* produced;
  bool* ok;
};

}  // namespace

FileDragOut::FileDragOut(FlView* view, FlBinaryMessenger* messenger)
    : view_(view) {
  g_object_add_weak_pointer(G_OBJECT(view_),
                            reinterpret_cast<gpointer*>(&view_));
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  channel_ =
      fl_method_channel_new(messenger, kChannelName, FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel_, OnMethodCall, this,
                                            nullptr);
  g_signal_connect(view_, "drag-data-get", G_CALLBACK(OnDragDataGet), this);
  g_signal_connect(view_, "drag-failed", G_CALLBACK(OnDragFailed), this);
  g_signal_connect(view_, "drag-end", G_CALLBACK(OnDragEnd), this);
}

FileDragOut::~FileDragOut() {
  if (watch_) g_source_remove(watch_);
  if (grab_watch_) g_source_remove(grab_watch_);
  if (after_end_) g_source_remove(after_end_);
  Ungrab();
  if (channel_) {
    fl_method_channel_set_method_call_handler(channel_, nullptr, nullptr,
                                              nullptr);
    g_clear_object(&channel_);
  }
  if (view_) {
    g_signal_handlers_disconnect_by_data(view_, this);
    g_object_remove_weak_pointer(G_OBJECT(view_),
                                 reinterpret_cast<gpointer*>(&view_));
  }
}

void FileDragOut::OnMethodCall(FlMethodChannel* channel, FlMethodCall* call,
                               gpointer user_data) {
  static_cast<FileDragOut*>(user_data)->HandleMethodCall(call);
}

void FileDragOut::HandleMethodCall(FlMethodCall* call) {
  if (strcmp(fl_method_call_get_name(call), "start") != 0) {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }
  const bool started = Start(fl_method_call_get_args(call));
  g_autoptr(FlValue) result = fl_value_new_bool(started);
  fl_method_call_respond_success(call, result, nullptr);
}

GdkDevice* FileDragOut::Pointer() {
  if (!view_) return nullptr;
  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(view_));
  GdkSeat* seat = display ? gdk_display_get_default_seat(display) : nullptr;
  return seat ? gdk_seat_get_pointer(seat) : nullptr;
}

GdkWindow* FileDragOut::EventWindow() {
  if (!view_) return nullptr;
  GtkWidget* box = FindEventBox(GTK_WIDGET(view_));
  GdkWindow* window =
      box ? gtk_widget_get_window(box) : nullptr;
  return window ? window : gtk_widget_get_window(GTK_WIDGET(view_));
}

bool FileDragOut::ButtonHeld() {
  GdkWindow* window = EventWindow();
  GdkDevice* pointer = Pointer();
  if (!window || !pointer) return false;
  GdkModifierType mask = static_cast<GdkModifierType>(0);
  gdk_window_get_device_position(window, pointer, nullptr, nullptr, &mask);
  return (mask & GDK_BUTTON1_MASK) != 0;
}

bool FileDragOut::IsOwnWindow(GdkWindow* window) {
  if (!window || !view_) return false;
  GtkWidget* toplevel = gtk_widget_get_toplevel(GTK_WIDGET(view_));
  GdkWindow* own = toplevel ? gtk_widget_get_window(toplevel) : nullptr;
  return own && gdk_window_get_toplevel(window) == own;
}

bool FileDragOut::PointerOverView() {
  if (!view_) return false;
  GtkWidget* widget = GTK_WIDGET(view_);
  GdkWindow* window = gtk_widget_get_window(widget);
  GdkDevice* pointer = Pointer();
  if (!window || !pointer) return false;
  gdouble x = 0;
  gdouble y = 0;
  gdk_window_get_device_position_double(window, pointer, &x, &y, nullptr);
  // The allocation is in the coordinates of the window the view draws in:
  // its own (from 0, 0) or, without one, its parent's.
  GtkAllocation area;
  gtk_widget_get_allocation(widget, &area);
  if (gtk_widget_get_has_window(widget)) area.x = area.y = 0;
  return x >= area.x && y >= area.y && x < area.x + area.width &&
         y < area.y + area.height;
}

bool FileDragOut::Start(FlValue* args) {
  if (drag_ || !view_ || !gtk_widget_get_realized(GTK_WIDGET(view_)) ||
      !args || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return false;
  }
  FlValue* id = fl_value_lookup_string(args, "id");
  FlValue* paths = fl_value_lookup_string(args, "paths");
  FlValue* directories = fl_value_lookup_string(args, "directories");
  if (!id || fl_value_get_type(id) != FL_VALUE_TYPE_INT || !paths ||
      fl_value_get_type(paths) != FL_VALUE_TYPE_LIST ||
      fl_value_get_length(paths) == 0 ||
      fl_value_get_length(paths) > kMaxPaths) {
    return false;
  }
  auto drag = std::make_shared<Drag>();
  drag->id = fl_value_get_int(id);
  for (size_t i = 0; i < fl_value_get_length(paths); i++) {
    FlValue* path = fl_value_get_list_value(paths, i);
    if (fl_value_get_type(path) != FL_VALUE_TYPE_STRING ||
        !g_path_is_absolute(fl_value_get_string(path))) {
      return false;
    }
    g_autofree gchar* uri =
        g_filename_to_uri(fl_value_get_string(path), nullptr, nullptr);
    if (!uri) return false;
    drag->uris.emplace_back(uri);
  }
  if (directories && fl_value_get_type(directories) == FL_VALUE_TYPE_LIST &&
      fl_value_get_length(directories) > 0) {
    FlValue* first = fl_value_get_list_value(directories, 0);
    drag->directory =
        fl_value_get_type(first) == FL_VALUE_TYPE_BOOL && fl_value_get_bool(first);
  }
  // The pointer must still be held: GTK takes over that very button.
  if (!ButtonHeld()) return false;
  // A grab handed back after an earlier return into the window.
  Ungrab();

  GtkTargetList* targets = gtk_target_list_new(nullptr, 0);
  gtk_target_list_add_uri_targets(targets, kUriListInfo);
  drag_ = drag;
  GdkDragContext* context = gtk_drag_begin_with_coordinates(
      GTK_WIDGET(view_), targets, GDK_ACTION_COPY, 1, nullptr, -1, -1);
  gtk_target_list_unref(targets);
  if (!context) {
    drag_.reset();
    return false;
  }
  drag->context = context;
  const gchar* icon = drag->directory ? "folder" : "text-x-generic";
  if (gtk_icon_theme_has_icon(gtk_icon_theme_get_default(), icon)) {
    gtk_drag_set_icon_name(context, icon, 0, 0);
  } else {
    gtk_drag_set_icon_default(context);
  }
  if (watch_) g_source_remove(watch_);
  watch_ = g_timeout_add(kWatchMilliseconds, OnWatch, this);
  g_debug("file drag %" G_GINT64_FORMAT " started with %zu item(s)", drag->id,
          drag->uris.size());
  return true;
}

gboolean FileDragOut::OnWatch(gpointer user_data) {
  auto* self = static_cast<FileDragOut*>(user_data);
  auto drag = self->drag_;
  if (!drag || drag->ended) {
    self->watch_ = 0;
    return G_SOURCE_REMOVE;
  }
  // Back over this window's view with the button held: the in-window drag
  // goes on (a download a receiver started while the pointer hovered over it
  // is stopped). The receiving window is the one GTK found under the
  // pointer, so a window covering this one is not mistaken for it. Its
  // title bar (a GTK header bar, or the window manager's frame) and borders
  // belong to the same toplevel but not to the view: Dart only takes the
  // drag back inside the view, and over them the OS drag goes on.
  if (self->IsOwnWindow(gdk_drag_context_get_dest_window(drag->context)) &&
      self->PointerOverView() && self->ButtonHeld()) {
    g_debug("file drag %" G_GINT64_FORMAT " came back", drag->id);
    drag->reentered = true;
    self->watch_ = 0;
    gtk_drag_cancel(drag->context);
    return G_SOURCE_REMOVE;
  }
  return G_SOURCE_CONTINUE;
}

void FileDragOut::OnDragDataGet(GtkWidget* widget, GdkDragContext* context,
                                GtkSelectionData* data, guint info, guint time,
                                gpointer user_data) {
  auto* self = static_cast<FileDragOut*>(user_data);
  auto drag = self->drag_;
  if (!drag || drag->context != context || info != kUriListInfo) return;
  // Never offered back to this window (its own drop target would upload the
  // downloaded copy again).
  if (self->IsOwnWindow(gdk_drag_context_get_dest_window(context))) return;
  if (!self->Produce(drag)) return;
  std::vector<gchar*> uris;
  for (auto& uri : drag->uris) uris.push_back(uri.data());
  uris.push_back(nullptr);
  gtk_selection_data_set_uris(data, uris.data());
}

bool FileDragOut::Produce(const std::shared_ptr<Drag>& drag) {
  if (!drag->produce_asked) {
    drag->produce_asked = true;
    g_autoptr(FlValue) args = fl_value_new_map();
    fl_value_set_string_take(args, "id", fl_value_new_int(drag->id));
    auto* reply = new ProduceReply{drag, &drag->produced, &drag->produce_ok};
    fl_method_channel_invoke_method(channel_, "produce", args, nullptr,
                                    OnProduceReply, reply);
    g_debug("file drag %" G_GINT64_FORMAT " asked for the files", drag->id);
  }
  // The receiver waits for the data; this main loop keeps running (Dart,
  // rendering, the rest of the window) until the download is done or failed.
  // The drag itself (its fields) stays alive through [drag].
  while (!drag->produced && view_) {
    g_main_context_iteration(nullptr, TRUE);
  }
  return drag->produced && drag->produce_ok;
}

void FileDragOut::OnProduceReply(GObject* object, GAsyncResult* result,
                                 gpointer user_data) {
  std::unique_ptr<ProduceReply> reply(static_cast<ProduceReply*>(user_data));
  g_autoptr(GError) error = nullptr;
  g_autoptr(FlMethodResponse) response = fl_method_channel_invoke_method_finish(
      FL_METHOD_CHANNEL(object), result, &error);
  bool ok = false;
  if (response) {
    FlValue* value = fl_method_response_get_result(response, nullptr);
    ok = value && fl_value_get_type(value) == FL_VALUE_TYPE_BOOL &&
         fl_value_get_bool(value);
  }
  // The flags live in the drag; it may have gone with the window.
  if (auto alive = reply->drag.lock()) {
    *reply->ok = ok;
    *reply->produced = true;
  }
}

gboolean FileDragOut::OnDragFailed(GtkWidget* widget, GdkDragContext* context,
                                   GtkDragResult result, gpointer user_data) {
  auto* self = static_cast<FileDragOut*>(user_data);
  if (!self->drag_ || self->drag_->context != context) return FALSE;
  g_debug("file drag %" G_GINT64_FORMAT " failed (%d)", self->drag_->id,
          result);
  // A receiver that read the files while the pointer hovered got no drop.
  // A drop that timed out (or failed otherwise) may still be read.
  self->drag_->no_drop = result == GTK_DRAG_RESULT_NO_TARGET ||
                         result == GTK_DRAG_RESULT_USER_CANCELLED ||
                         result == GTK_DRAG_RESULT_GRAB_BROKEN;
  // No "snap back" animation: the row is still in the window.
  return TRUE;
}

void FileDragOut::OnDragEnd(GtkWidget* widget, GdkDragContext* context,
                            gpointer user_data) {
  auto* self = static_cast<FileDragOut*>(user_data);
  auto drag = self->drag_;
  if (!drag || drag->context != context) return;
  self->Ended(drag);
}

void FileDragOut::Ended(const std::shared_ptr<Drag>& drag) {
  drag->ended = true;
  drag_.reset();
  if (watch_) {
    g_source_remove(watch_);
    watch_ = 0;
  }
  // Dropped on a receiver: it may still ask for the files.
  const char* result =
      drag->reentered ? "reentered"
      : drag->no_drop ? "cancelled"
      : drag->produce_asked || gdk_drag_drop_succeeded(drag->context)
          ? "dropped"
          : "cancelled";
  g_debug("file drag %" G_GINT64_FORMAT " ended: %s", drag->id, result);
  // After GTK released its grab: hand the pointer back to the view, or end
  // the view's drag.
  finished_ = drag;
  if (!after_end_) after_end_ = g_idle_add(OnAfterEnd, this);
  Notify("ended", drag->id, result);
}

gboolean FileDragOut::OnAfterEnd(gpointer user_data) {
  auto* self = static_cast<FileDragOut*>(user_data);
  self->after_end_ = 0;
  auto drag = std::move(self->finished_);
  if (!drag || self->drag_) return G_SOURCE_REMOVE;
  if (drag->reentered && self->ButtonHeld()) {
    self->GrabView();
  } else {
    self->ReleaseView();
  }
  return G_SOURCE_REMOVE;
}

void FileDragOut::Notify(const char* method, int64_t id, const char* result) {
  if (!channel_) return;
  g_autoptr(FlValue) args = fl_value_new_map();
  fl_value_set_string_take(args, "id", fl_value_new_int(id));
  if (result) fl_value_set_string_take(args, "result", fl_value_new_string(result));
  fl_method_channel_invoke_method(channel_, method, args, nullptr, nullptr,
                                  nullptr);
}

void FileDragOut::ReleaseView() {
  GdkWindow* window = EventWindow();
  GdkDevice* pointer = Pointer();
  if (!window || !pointer) return;
  GdkEvent* event = gdk_event_new(GDK_BUTTON_RELEASE);
  event->button.window = GDK_WINDOW(g_object_ref(window));
  event->button.send_event = TRUE;
  event->button.time = GDK_CURRENT_TIME;
#ifdef GDK_WINDOWING_X11
  if (GDK_IS_X11_WINDOW(window)) {
    event->button.time = gdk_x11_get_server_time(window);
  }
#endif
  event->button.x = kNowhere;
  event->button.y = kNowhere;
  event->button.x_root = kNowhere;
  event->button.y_root = kNowhere;
  event->button.state = GDK_BUTTON1_MASK;
  event->button.button = 1;
  gdk_event_set_device(event, pointer);
  gdk_event_set_source_device(event, pointer);
  gtk_main_do_event(event);
  gdk_event_free(event);
}

void FileDragOut::GrabView() {
  GdkWindow* window = EventWindow();
  GdkDisplay* display = view_ ? gtk_widget_get_display(GTK_WIDGET(view_)) : nullptr;
  if (!window || !display) return;
  // Every pointer event goes to the view, also outside the window, the way
  // the held button's own grab did before GTK took it.
  const GdkGrabStatus status = gdk_seat_grab(
      gdk_display_get_default_seat(display), window,
      GDK_SEAT_CAPABILITY_ALL_POINTING, FALSE, nullptr, nullptr, nullptr,
      nullptr);
  if (status != GDK_GRAB_SUCCESS) {
    g_debug("file drag: pointer not handed back (%d)", status);
    return;
  }
  grabbed_ = true;
  if (!grab_watch_) {
    grab_watch_ = g_timeout_add(kWatchMilliseconds, OnGrabWatch, this);
  }
}

gboolean FileDragOut::OnGrabWatch(gpointer user_data) {
  auto* self = static_cast<FileDragOut*>(user_data);
  if (self->grabbed_ && self->ButtonHeld()) return G_SOURCE_CONTINUE;
  // The view saw the release itself; only the grab is left.
  self->grab_watch_ = 0;
  self->Ungrab();
  return G_SOURCE_REMOVE;
}

void FileDragOut::Ungrab() {
  if (grab_watch_) {
    g_source_remove(grab_watch_);
    grab_watch_ = 0;
  }
  if (!grabbed_) return;
  grabbed_ = false;
  if (!view_) return;
  GdkDisplay* display = gtk_widget_get_display(GTK_WIDGET(view_));
  if (display) gdk_seat_ungrab(gdk_display_get_default_seat(display));
}
