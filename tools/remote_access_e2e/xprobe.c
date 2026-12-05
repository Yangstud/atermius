// Headless X11 helper for linux_packaged_check.py (adapted from the
// release tools' tray tests).
//   xprobe list            -> "<id> pid=<pid> map=<viewable|unmapped|unviewable> <w>x<h>+<x>+<y> <name>"
//   xprobe close <id>      -> sends WM_DELETE_WINDOW, as a title bar's close button does
//   xprobe click <x> <y>   -> left click at root coordinates (XTest)
//   xprobe scroll <x> <y> <n> -> n wheel steps at root coordinates; down when
//                             n > 0, up when n < 0 (XTest)
//   xprobe key <keysym>... -> key presses, e.g. "key Tab Return" (XTest)
//   xprobe type <text>     -> types printable ASCII, pressing Shift where the
//                             US layout needs it (XTest)
//
// Build: cc -O2 -o xprobe xprobe.c -lX11 -lXtst
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/XTest.h>
#include <X11/XKBlib.h>
#include <X11/keysym.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static Display* dpy;
static Atom wm_protocols, wm_delete, net_wm_pid, net_wm_name, utf8;

static int ignore_error(Display* d, XErrorEvent* e) { return 0; }

static long get_pid(Window w) {
  Atom type;
  int format;
  unsigned long n, after;
  unsigned char* data = NULL;
  long pid = -1;
  if (XGetWindowProperty(dpy, w, net_wm_pid, 0, 1, False, XA_CARDINAL, &type,
                         &format, &n, &after, &data) == Success &&
      data) {
    if (n == 1 && format == 32) pid = *(unsigned long*)data;
    XFree(data);
  }
  return pid;
}

static int has_protocols(Window w) {
  Atom* protocols = NULL;
  int n = 0;
  int found = 0;
  if (XGetWMProtocols(dpy, w, &protocols, &n) && protocols) {
    for (int i = 0; i < n; i++)
      if (protocols[i] == wm_delete) found = 1;
    XFree(protocols);
  }
  return found;
}

static void name_of(Window w, char* out, size_t size) {
  Atom type;
  int format;
  unsigned long n, after;
  unsigned char* data = NULL;
  out[0] = 0;
  if (XGetWindowProperty(dpy, w, net_wm_name, 0, 256, False, utf8, &type,
                         &format, &n, &after, &data) == Success &&
      data) {
    snprintf(out, size, "%s", (char*)data);
    XFree(data);
  }
}

static void walk(Window w) {
  Window root, parent, *children = NULL;
  unsigned int n = 0;
  if (has_protocols(w)) {
    XWindowAttributes a;
    char name[300];
    if (XGetWindowAttributes(dpy, w, &a)) {
      int x = 0, y = 0;
      Window child;
      XTranslateCoordinates(dpy, w, a.root, 0, 0, &x, &y, &child);
      name_of(w, name, sizeof name);
      printf("0x%lx pid=%ld map=%s %dx%d+%d+%d %s\n", w, get_pid(w),
             a.map_state == IsViewable   ? "viewable"
             : a.map_state == IsUnmapped ? "unmapped"
                                         : "unviewable",
             a.width, a.height, x, y, name);
    }
  }
  if (!XQueryTree(dpy, w, &root, &parent, &children, &n)) return;
  for (unsigned int i = 0; i < n; i++) walk(children[i]);
  if (children) XFree(children);
}

static void tap(KeyCode code, int shift) {
  KeyCode shift_code = XKeysymToKeycode(dpy, XK_Shift_L);
  if (shift) {
    XTestFakeKeyEvent(dpy, shift_code, True, 0);
    XFlush(dpy);
    usleep(20000);
  }
  XTestFakeKeyEvent(dpy, code, True, 0);
  XFlush(dpy);
  usleep(30000);
  XTestFakeKeyEvent(dpy, code, False, 0);
  XFlush(dpy);
  usleep(30000);
  if (shift) {
    XTestFakeKeyEvent(dpy, shift_code, False, 0);
    XFlush(dpy);
    usleep(20000);
  }
}

static int type_char(unsigned char c) {
  KeySym sym = c == ' ' ? XK_space : (KeySym)c;  // Latin-1 keysyms equal the code
  KeyCode code = XKeysymToKeycode(dpy, sym);
  if (!code) return 0;
  int shift = XkbKeycodeToKeysym(dpy, code, 0, 0) != sym &&
              XkbKeycodeToKeysym(dpy, code, 0, 1) == sym;
  tap(code, shift);
  return 1;
}

int main(int argc, char** argv) {
  dpy = XOpenDisplay(NULL);
  if (!dpy) {
    fprintf(stderr, "no display\n");
    return 2;
  }
  XSetErrorHandler(ignore_error);
  wm_protocols = XInternAtom(dpy, "WM_PROTOCOLS", False);
  wm_delete = XInternAtom(dpy, "WM_DELETE_WINDOW", False);
  net_wm_pid = XInternAtom(dpy, "_NET_WM_PID", False);
  net_wm_name = XInternAtom(dpy, "_NET_WM_NAME", False);
  utf8 = XInternAtom(dpy, "UTF8_STRING", False);
  if (argc >= 2 && !strcmp(argv[1], "list")) {
    walk(DefaultRootWindow(dpy));
  } else if (argc >= 3 && !strcmp(argv[1], "close")) {
    Window w = strtoul(argv[2], NULL, 0);
    XEvent e;
    memset(&e, 0, sizeof e);
    e.xclient.type = ClientMessage;
    e.xclient.window = w;
    e.xclient.message_type = wm_protocols;
    e.xclient.format = 32;
    e.xclient.data.l[0] = wm_delete;
    e.xclient.data.l[1] = CurrentTime;
    XSendEvent(dpy, w, False, NoEventMask, &e);
    XSync(dpy, False);
  } else if (argc >= 4 && !strcmp(argv[1], "click")) {
    XTestFakeMotionEvent(dpy, -1, atoi(argv[2]), atoi(argv[3]), 0);
    XFlush(dpy);
    usleep(200000);
    XTestFakeButtonEvent(dpy, 1, True, 0);
    XFlush(dpy);
    usleep(100000);
    XTestFakeButtonEvent(dpy, 1, False, 0);
    XFlush(dpy);
    usleep(200000);
  } else if (argc >= 5 && !strcmp(argv[1], "scroll")) {
    int steps = atoi(argv[4]);
    unsigned int button = steps < 0 ? 4 : 5;
    XTestFakeMotionEvent(dpy, -1, atoi(argv[2]), atoi(argv[3]), 0);
    XFlush(dpy);
    usleep(150000);
    for (int i = 0; i < abs(steps); i++) {
      XTestFakeButtonEvent(dpy, button, True, 0);
      XTestFakeButtonEvent(dpy, button, False, 0);
      XFlush(dpy);
      usleep(60000);
    }
  } else if (argc >= 3 && !strcmp(argv[1], "key")) {
    for (int i = 2; i < argc; i++) {
      KeyCode code = XKeysymToKeycode(dpy, XStringToKeysym(argv[i]));
      if (!code) {
        fprintf(stderr, "no key %s\n", argv[i]);
        return 2;
      }
      tap(code, 0);
    }
  } else if (argc >= 3 && !strcmp(argv[1], "type")) {
    for (const char* p = argv[2]; *p; p++) {
      if (!type_char((unsigned char)*p)) {
        fprintf(stderr, "cannot type %c\n", *p);
        return 2;
      }
    }
  } else {
    fprintf(stderr,
            "usage: xprobe list | close <id> | click <x> <y> | scroll <x> <y> <n> | "
            "key <keysym>... | "
            "type <text>\n");
    return 2;
  }
  XCloseDisplay(dpy);
  return 0;
}
