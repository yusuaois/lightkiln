#include "icon_style.h"

#include <objbase.h>
#include <shlobj.h>
#include <wrl/client.h>

#include <utility>

namespace {

using Microsoft::WRL::ComPtr;

HICON LoadIconFor(HWND window, int id, int metric) {
  const int size =
      ::GetSystemMetricsForDpi(metric, ::GetDpiForWindow(window));
  return static_cast<HICON>(
      ::LoadImageW(::GetModuleHandleW(nullptr), MAKEINTRESOURCEW(id),
                   IMAGE_ICON, size, size, LR_DEFAULTCOLOR));
}

void SetWindowIcon(HWND window, WPARAM type, HICON icon) {
  const LRESULT old = ::SendMessageW(window, WM_SETICON, type,
                                     reinterpret_cast<LPARAM>(icon));
  // Zero at first: then the window has the icon of its class.
  if (old) {
    ::DestroyIcon(reinterpret_cast<HICON>(old));
  }
}

// The name of the file |path|, without its folder.
const wchar_t* FileName(const wchar_t* path) {
  const wchar_t* slash = ::wcsrchr(path, L'\\');
  return slash ? slash + 1 : path;
}

// Returns false if the shortcut |path| starts |program| but can't be changed.
bool SetShortcutIcon(const std::wstring& path, const wchar_t* program,
                     int id) {
  ComPtr<IShellLinkW> link;
  ComPtr<IPersistFile> file;
  wchar_t target[MAX_PATH];
  if (FAILED(::CoCreateInstance(CLSID_ShellLink, nullptr, CLSCTX_INPROC_SERVER,
                                IID_PPV_ARGS(&link))) ||
      FAILED(link.As(&file)) || FAILED(file->Load(path.c_str(), STGM_READ)) ||
      link->GetPath(target, MAX_PATH, nullptr, 0) != S_OK ||
      ::lstrcmpiW(target, program) != 0) {
    return true;
  }
  wchar_t icon[MAX_PATH] = L"";
  int index = 0;
  link->GetIconLocation(icon, MAX_PATH, &index);
  if (icon[0] && ::lstrcmpiW(FileName(icon), FileName(program)) != 0) {
    return true;  // Somebody has chosen another icon for this shortcut.
  }
  // A negative index is the number of an icon.
  if (index == -id && ::lstrcmpiW(icon, program) == 0) {
    return true;
  }
  if (FAILED(link->SetIconLocation(program, -id)) ||
      FAILED(file->Save(path.c_str(), TRUE))) {
    return false;
  }
  ::SHChangeNotify(SHCNE_UPDATEITEM, SHCNF_PATHW, path.c_str(), nullptr);
  return true;
}

void SetShortcutIcons(const std::wstring& folder, const wchar_t* program,
                      int id, std::vector<std::wstring>* left) {
  WIN32_FIND_DATAW entry;
  const HANDLE search =
      ::FindFirstFileW((folder + L"\\*.lnk").c_str(), &entry);
  if (search == INVALID_HANDLE_VALUE) {
    return;
  }
  do {
    // Reading a file that is only in the cloud would download it.
    if (entry.dwFileAttributes & FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS) {
      continue;
    }
    const std::wstring path = folder + L"\\" + entry.cFileName;
    if (!SetShortcutIcon(path, program, id)) {
      left->push_back(path);
    }
  } while (::FindNextFileW(search, &entry));
  ::FindClose(search);
}

}  // namespace

bool SetIconStyle(HWND window, int id, std::vector<std::wstring>* left) {
  const HICON big_icon = LoadIconFor(window, id, SM_CXICON);
  const HICON small_icon = LoadIconFor(window, id, SM_CXSMICON);
  if (!big_icon || !small_icon) {
    return false;
  }
  SetWindowIcon(window, ICON_BIG, big_icon);
  SetWindowIcon(window, ICON_SMALL, small_icon);

  wchar_t program[MAX_PATH];
  const DWORD length = ::GetModuleFileNameW(nullptr, program, MAX_PATH);
  if (length == 0 || length == MAX_PATH) {
    return true;  // Shortcuts have no longer paths either.
  }
  const std::pair<const KNOWNFOLDERID&, const wchar_t*> folders[] = {
      {FOLDERID_Programs, L""},
      {FOLDERID_Desktop, L""},
      {FOLDERID_UserPinned, L"\\TaskBar"},
  };
  for (const auto& [folder, subfolder] : folders) {
    PWSTR path = nullptr;
    if (SUCCEEDED(::SHGetKnownFolderPath(folder, 0, nullptr, &path))) {
      SetShortcutIcons(std::wstring(path) + subfolder, program, id, left);
    }
    ::CoTaskMemFree(path);
  }
  return true;
}
