#ifndef RUNNER_FILE_DRAG_OUT_H_
#define RUNNER_FILE_DRAG_OUT_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

#include <memory>
#include <string>
#include <vector>

// Remote files dragged out of the window: the "atermius/file_drag_out"
// channel of lib/platform/native_file_drag_io.dart.
//
// Dart's in-window drag reaches the edge of the window with the button still
// held and asks for "start" with the local paths the entries will have. A
// GTK drag of text/uri-list then takes over from the Flutter view. Nothing
// exists at those paths yet: when a receiving application asks for the
// data, drag-data-get asks Dart to "produce" the files and keeps the main
// loop running until they are downloaded. Most receivers ask on the drop;
// some read the files while the pointer is over them and accept the drop
// only once they have them (GNOME Files, any GTK4 drop target that
// preloads): those get them downloaded while the pointer hovers, and a drag
// that then ends without a drop is reported as such, so Dart stops the
// download. Coming back over this window's view with the button held
// cancels the GTK drag and hands the pointer back to the view, so the
// in-window drag goes on. After a drop or a cancel the view is sent a
// release far away from everything, which ends its drag (GTK took the real
// release).
class FileDragOut {
 public:
  FileDragOut(FlView* view, FlBinaryMessenger* messenger);
  ~FileDragOut();

  FileDragOut(const FileDragOut&) = delete;
  FileDragOut& operator=(const FileDragOut&) = delete;

 private:
  struct Drag {
    int64_t id = 0;
    std::vector<std::string> uris;
    bool directory = false;
    GdkDragContext* context = nullptr;
    bool produce_asked = false;
    bool produced = false;
    bool produce_ok = false;
    bool reentered = false;
    // Released where nothing took it, Esc, or the grab was lost.
    bool no_drop = false;
    bool ended = false;
  };

  void HandleMethodCall(FlMethodCall* call);
  bool Start(FlValue* args);
  bool Produce(const std::shared_ptr<Drag>& drag);
  void Ended(const std::shared_ptr<Drag>& drag);
  void Notify(const char* method, int64_t id, const char* result);
  bool ButtonHeld();
  bool IsOwnWindow(GdkWindow* window);
  // Whether the pointer is over the Flutter view (not the title bar or the
  // borders of its window).
  bool PointerOverView();
  GdkWindow* EventWindow();
  GdkDevice* Pointer();
  void ReleaseView();
  void GrabView();
  void Ungrab();

  static void OnMethodCall(FlMethodChannel* channel, FlMethodCall* call,
                           gpointer user_data);
  static void OnProduceReply(GObject* object, GAsyncResult* result,
                             gpointer user_data);
  static void OnDragDataGet(GtkWidget* widget, GdkDragContext* context,
                            GtkSelectionData* data, guint info, guint time,
                            gpointer user_data);
  static gboolean OnDragFailed(GtkWidget* widget, GdkDragContext* context,
                               GtkDragResult result, gpointer user_data);
  static void OnDragEnd(GtkWidget* widget, GdkDragContext* context,
                        gpointer user_data);
  static gboolean OnWatch(gpointer user_data);
  static gboolean OnGrabWatch(gpointer user_data);
  static gboolean OnAfterEnd(gpointer user_data);

  // Cleared by GObject when the view is finalized.
  FlView* view_;
  FlMethodChannel* channel_ = nullptr;
  std::shared_ptr<Drag> drag_;
  // Set while a drag ended and its follow-up (release or grab) is pending.
  std::shared_ptr<Drag> finished_;
  guint watch_ = 0;
  guint grab_watch_ = 0;
  guint after_end_ = 0;
  bool grabbed_ = false;
};

#endif  // RUNNER_FILE_DRAG_OUT_H_
