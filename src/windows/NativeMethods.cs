using System;
using System.Runtime.InteropServices;

namespace AppleMusicLyricsTranslator;

internal static class NativeMethods
{
    public const int GWL_EXSTYLE = -20;
    public const int WS_EX_TRANSPARENT = 0x00000020;
    public const int WS_EX_TOOLWINDOW = 0x00000080;

    public const int WM_NCHITTEST = 0x0084;
    public const int WM_HOTKEY = 0x0312;

    public const int HTCLIENT = 1;
    public const int HTLEFT = 10;
    public const int HTRIGHT = 11;
    public const int HTTOP = 12;
    public const int HTTOPLEFT = 13;
    public const int HTTOPRIGHT = 14;
    public const int HTBOTTOM = 15;
    public const int HTBOTTOMLEFT = 16;
    public const int HTBOTTOMRIGHT = 17;

    public const uint MOD_ALT = 0x0001;
    public const uint MOD_CONTROL = 0x0002;
    public const uint MOD_SHIFT = 0x0004;
    public const uint MOD_NOREPEAT = 0x4000;

    public const uint VK_L = 0x4C;
    public const uint VK_K = 0x4B;
    public const uint VK_0 = 0x30;
    public const uint VK_OEM_4 = 0xDB; // '['
    public const uint VK_OEM_6 = 0xDD; // ']'

    public const int HOTKEY_TOGGLE_WINDOW = 9001;
    public const int HOTKEY_TOGGLE_CLICKTHROUGH = 9002;
    public const int HOTKEY_OFFSET_EARLIER = 9003;
    public const int HOTKEY_OFFSET_LATER = 9004;
    public const int HOTKEY_OFFSET_RESET = 9005;

    [DllImport("user32.dll", SetLastError = true)]
    public static extern int GetWindowLong(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool UnregisterHotKey(IntPtr hWnd, int id);
}
