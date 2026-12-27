#ifndef RUNNER_ICON_STYLE_H_
#define RUNNER_ICON_STYLE_H_

#include <windows.h>

#include <string>
#include <vector>

// Gives |window| and the shortcuts to this program the icon with the number
// |id| in Runner.rc. Puts the shortcuts that can't be changed into |left|.
// Returns false if there is no such icon.
bool SetIconStyle(HWND window, int id, std::vector<std::wstring>* left);

#endif  // RUNNER_ICON_STYLE_H_
