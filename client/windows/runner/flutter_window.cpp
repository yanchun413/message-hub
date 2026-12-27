#include "flutter_window.h"

#include <optional>
#include <shellapi.h>
#include <shlobj.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"

namespace {
// Windows owns the data after a successful SetClipboardData.
bool PutClipboard(UINT format, HGLOBAL data) {
  if (SetClipboardData(format, data)) return true;
  GlobalFree(data);
  return false;
}

bool CopyAttachment(HWND hwnd, const flutter::EncodableMap& args) {
  using Value = flutter::EncodableValue;
  const auto& utf8 = std::get<std::string>(args.at(Value("path")));
  const int n = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.c_str(), -1, nullptr, 0);
  if (n < 2) return false;
  auto files = GlobalAlloc(GHND, sizeof(DROPFILES) + (static_cast<size_t>(n) + 1) * sizeof(wchar_t));
  if (!files) return false;
  auto drop = static_cast<DROPFILES*>(GlobalLock(files));
  if (!drop) { GlobalFree(files); return false; }
  drop->pFiles = sizeof(DROPFILES);
  drop->fWide = TRUE;
  MultiByteToWideChar(CP_UTF8, 0, utf8.c_str(), -1, reinterpret_cast<wchar_t*>(drop + 1), n);
  GlobalUnlock(files);

  HGLOBAL dib = nullptr;
  const auto pixels = args.find(Value("rgba"));
  if (pixels != args.end()) {
    const auto& rgba = std::get<std::vector<uint8_t>>(pixels->second);
    const int width = std::get<int>(args.at(Value("width")));
    const int height = std::get<int>(args.at(Value("height")));
    if (width > 0 && height > 0 && static_cast<size_t>(width) * height * 4 == rgba.size()) {
      dib = GlobalAlloc(GHND, sizeof(BITMAPINFOHEADER) + rgba.size());
      auto header = dib ? static_cast<BITMAPINFOHEADER*>(GlobalLock(dib)) : nullptr;
      if (header) {
        header->biSize = sizeof(BITMAPINFOHEADER);
        header->biWidth = width;
        header->biHeight = -height;  // top-down rows
        header->biPlanes = 1;
        header->biBitCount = 32;
        header->biCompression = BI_RGB;
        auto dst = reinterpret_cast<uint8_t*>(header + 1);
        for (size_t i = 0; i < rgba.size(); i += 4) {
          dst[i] = rgba[i+2]; dst[i+1] = rgba[i+1]; dst[i+2] = rgba[i]; dst[i+3] = rgba[i+3];
        }
        GlobalUnlock(dib);
      } else if (dib) { GlobalFree(dib); dib = nullptr; }
    }
  }
  if (!OpenClipboard(hwnd)) {
    GlobalFree(files);
    if (dib) GlobalFree(dib);
    return false;
  }
  EmptyClipboard();
  const bool bitmap = dib && PutClipboard(CF_DIB, dib);
  const bool file = PutClipboard(CF_HDROP, files);
  CloseClipboard();
  return bitmap || file;
}
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  flutter::MethodChannel<flutter::EncodableValue> clipboard(
      flutter_controller_->engine()->messenger(), "net.messagehub/files",
      &flutter::StandardMethodCodec::GetInstance());
  clipboard.SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() != "copy") { result->NotImplemented(); return; }
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (args && CopyAttachment(GetHandle(), *args)) {
      result->Success();
    } else {
      result->Error("clipboard", "Clipboard unavailable");
    }
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
