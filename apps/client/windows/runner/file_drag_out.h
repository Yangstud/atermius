#ifndef RUNNER_FILE_DRAG_OUT_H_
#define RUNNER_FILE_DRAG_OUT_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <cstdint>
#include <memory>
#include <optional>
#include <set>
#include <string>
#include <vector>

class FileDragDataObject;

// Remote files dragged out of the window: the "atermius/file_drag_out"
// channel of lib/platform/native_file_drag_io.dart.
//
// Dart's in-window drag reaches the edge of the view with the button still
// held and asks for "start" with the local paths the entries will have. The
// OLE drag (DoDragDrop) then runs from the top-level message loop, never
// inside a Dart call. Its data object offers CF_HDROP rendered on request:
// before the drop the receiver only sees the paths; once dropped, GetData
// asks Dart to "produce" the files and keeps pumping messages (Dart runs on
// this thread) until they are downloaded. Receivers that support it (the
// Explorer) take the data asynchronously (IDataObjectAsyncCapability): the
// drop returns at once and they report the end of their copy, which Dart
// hears as "finished". Coming back over the view with the button held
// cancels the OLE drag and gives the view the mouse again, so the in-window
// drag goes on. After a drop or a cancel the view is sent a release far away
// from everything, which ends its drag (OLE took the real release).
class FileDragOut {
public:
  FileDragOut(flutter::BinaryMessenger *messenger, HWND window, HWND view);
  ~FileDragOut();

  FileDragOut(const FileDragOut &) = delete;
  FileDragOut &operator=(const FileDragOut &) = delete;

  // The message "start" posts to the top-level window.
  std::optional<LRESULT> HandleMessage(UINT message, WPARAM wparam,
                                       LPARAM lparam);

  // For the data object, on this thread.
  bool Produce(FileDragDataObject *data);
  void Finished(int64_t id);
  void Forget(FileDragDataObject *data);
  bool OverView() const;

private:
  struct Request {
    int64_t id = 0;
    std::vector<std::wstring> paths;
  };

  bool Start(const flutter::EncodableValue *arguments);
  void RunDrag();
  void Notify(const char *method, int64_t id, const char *result);
  bool ButtonHeld() const;
  void ReleaseView();

  HWND window_;
  HWND view_;
  bool ole_initialized_ = false;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  std::optional<Request> pending_;
  bool dragging_ = false;
  // Nested message loops waiting for Dart in GetData.
  int waiting_ = 0;
  // Cleared when this object goes while a nested loop still runs.
  std::shared_ptr<bool> alive_;
  std::set<FileDragDataObject *> live_;
};

#endif // RUNNER_FILE_DRAG_OUT_H_
