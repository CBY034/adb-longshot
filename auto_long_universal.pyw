import json
import os
import shutil
import subprocess
import sys
import threading
import time
from datetime import datetime
import tkinter as tk
from tkinter import messagebox

import cv2
import numpy as np
from PIL import Image, ImageDraw

if getattr(sys, "frozen", False):
    BASE_DIR = os.path.dirname(os.path.abspath(sys.executable))
else:
    BASE_DIR = os.path.dirname(os.path.abspath(__file__))

CONFIG_PATH = os.path.join(BASE_DIR, "config.json")
ICON_PATH = os.path.join(BASE_DIR, "app.ico")


def load_config():
    if os.path.exists(CONFIG_PATH):
        try:
            with open(CONFIG_PATH, "r", encoding="utf-8-sig") as f:
                data = json.load(f)
                if isinstance(data, dict):
                    return data
        except Exception:
            pass
    return {}


CFG = load_config()
DEFAULT_SAVE_DIR = os.path.join(os.path.expanduser("~"), "Pictures", "adb截圖")
SAVE_DIR = CFG.get("save_dir") or DEFAULT_SAVE_DIR
OUT_DIR = os.path.join(SAVE_DIR, "parts")

MAX_UP_STEPS = 10
MAX_FRAMES = 24
NO_WIN = subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0

BG = "#1E1F22"
TRACK = "#34373D"
ACCENT = "#4C9AFF"
TEXT_MAIN = "#F2F3F5"
TEXT_SUB = "#9DA3AE"


def get_adb_bin():
    cfg_adb_dir = CFG.get("adb_dir")
    if cfg_adb_dir:
        cfg_adb = os.path.join(cfg_adb_dir, "adb.exe")
        if os.path.exists(cfg_adb):
            return cfg_adb
    local_adb = os.path.join(BASE_DIR, "adb.exe")
    if os.path.exists(local_adb):
        return local_adb
    return "adb"


def ensure_icon():
    if os.path.exists(ICON_PATH):
        return
    size = 256
    img = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    d.rounded_rectangle([12, 12, 244, 244], radius=56, fill="#1E293B", outline="#334155", width=6)
    d.rounded_rectangle([76, 44, 180, 212], radius=20, outline="#F8FAFC", width=10)
    d.rounded_rectangle([94, 70, 162, 112], radius=8, fill="#4C9AFF")
    d.rounded_rectangle([94, 124, 162, 150], radius=8, fill="#93C5FD")
    d.line([(112, 170), (128, 188), (144, 170)], fill="#F8FAFC", width=9, joint="curve")
    img.save(ICON_PATH, format="ICO", sizes=[(256, 256), (128, 128), (64, 64), (48, 48), (32, 32), (16, 16)])


def find_device(adb_bin):
    try:
        out = subprocess.check_output(
            [adb_bin, "devices"],
            stderr=subprocess.STDOUT,
            creationflags=NO_WIN,
        ).decode("utf-8", errors="ignore")
    except FileNotFoundError:
        raise RuntimeError("找不到 adb，請先安裝 Android Platform Tools 或在設定精靈指定 ADB 位置。")

    mode = (CFG.get("conn_mode") or "usb").strip().lower()
    target_addr = (CFG.get("wireless_addr") or "").strip()
    selected_serial = (CFG.get("selected_serial") or "").strip()

    devices = []
    unauthorized = False
    for line in out.splitlines()[1:]:
        parts = line.strip().split()
        if len(parts) >= 2:
            serial, state = parts[0], parts[1]
            if state == "device":
                devices.append(serial)
            elif state == "unauthorized":
                unauthorized = True

    if mode == "wireless":
        wireless_devs = [s for s in devices if ":" in s]
        if selected_serial and selected_serial in wireless_devs:
            return selected_serial
        if target_addr and target_addr in wireless_devs:
            return target_addr
        if wireless_devs:
            return wireless_devs[0]
        raise RuntimeError("找不到已連線的無線 ADB 裝置，請先在捷徑視窗輸入 IP 與連接埠並按連線。")

    usb_devs = [s for s in devices if ":" not in s]
    if selected_serial and selected_serial in usb_devs:
        return selected_serial
    if usb_devs:
        return usb_devs[0]

    if unauthorized:
        raise RuntimeError("手機尚未授權這台電腦，請在手機螢幕上勾選並按下「允許 USB 偵錯」。")
    raise RuntimeError("找不到已連線的 Android 裝置，請確認傳輸線與 USB 偵錯已開啟。")


def capture(adb_bin, serial, path=None):
    data = subprocess.check_output(
        [adb_bin, "-s", serial, "exec-out", "screencap", "-p"],
        creationflags=NO_WIN,
    )
    if path:
        with open(path, "wb") as f:
            f.write(data)
    arr = np.frombuffer(data, dtype=np.uint8)
    img = cv2.imdecode(arr, cv2.IMREAD_COLOR)
    if img is None:
        raise RuntimeError("截圖資料讀取失敗，請確認手機螢幕未鎖定且該 App 未禁止截圖。")
    return img


def get_layout(img):
    h, w = img.shape[:2]
    top = int(h * 0.10)
    bot = int(h * 0.025)
    margin = int(h * 0.0625)
    ref_h = int(h * 0.075)
    x = w // 2
    swipe_up = [x, int(h * 0.22), x, int(h * 0.84), 100]
    swipe_down = [x, int(h * 0.69), x, int(h * 0.375), 800]
    return top, bot, margin, ref_h, swipe_up, swipe_down


def run_swipe(adb_bin, serial, coords):
    cmd = [adb_bin, "-s", serial, "shell", "input", "swipe"] + [str(v) for v in coords]
    subprocess.run(cmd, check=True, creationflags=NO_WIN)


class ModernProgressBar(tk.Canvas):
    def __init__(self, master, width=316, height=10, bg=BG, track=TRACK, color=ACCENT):
        super().__init__(master, width=width, height=height, bg=bg, highlightthickness=0, bd=0)
        self.w = width
        self.h = height
        self.r = height // 2
        self.track_color = track
        self.bar_color = color
        self.mode = "indeterminate"
        self.pos = 0.0
        self.direction = 1
        self.progress = 0.0
        self._anim_id = None
        self.draw()

    def _round_rect(self, x1, y1, x2, y2, r, fill):
        r = min(r, (x2 - x1) / 2, (y2 - y1) / 2)
        if x2 - x1 <= 1:
            return
        self.create_oval(x1, y1, x1 + 2 * r, y2, fill=fill, outline="")
        self.create_oval(x2 - 2 * r, y1, x2, y2, fill=fill, outline="")
        self.create_rectangle(x1 + r, y1, x2 - r, y2, fill=fill, outline="")

    def draw(self):
        self.delete("all")
        self._round_rect(0, 0, self.w, self.h, self.r, self.track_color)
        if self.mode == "indeterminate":
            seg_w = self.w * 0.30
            x1 = self.pos * (self.w - seg_w)
            self._round_rect(x1, 0, x1 + seg_w, self.h, self.r, self.bar_color)
        else:
            fill_w = max(0.0, min(1.0, self.progress)) * self.w
            if fill_w >= self.h:
                self._round_rect(0, 0, fill_w, self.h, self.r, self.bar_color)

    def start(self):
        self.mode = "indeterminate"
        if self._anim_id is None:
            self._animate()

    def stop(self):
        if self._anim_id is not None:
            self.after_cancel(self._anim_id)
            self._anim_id = None

    def _animate(self):
        if self.mode != "indeterminate":
            self._anim_id = None
            return
        self.pos += 0.032 * self.direction
        if self.pos >= 1.0:
            self.pos = 1.0
            self.direction = -1
        elif self.pos <= 0.0:
            self.pos = 0.0
            self.direction = 1
        self.draw()
        self._anim_id = self.after(16, self._animate)

    def set_progress(self, value, maximum=1.0):
        self.stop()
        self.mode = "determinate"
        self.progress = value / maximum if maximum else 0.0
        self.draw()


class LongShotApp:
    def __init__(self, root):
        self.root = root
        root.title("ADB 長截圖（通用版）")
        root.configure(bg=BG)
        root.geometry("364x136")
        root.resizable(False, False)

        if os.path.exists(ICON_PATH):
            root.iconbitmap(ICON_PATH)

        root.update_idletasks()
        x = (root.winfo_screenwidth() - 364) // 2
        y = (root.winfo_screenheight() - 136) // 2
        root.geometry(f"+{x}+{y}")

        self.status_var = tk.StringVar(value="偵測裝置中...")
        self.detail_var = tk.StringVar(value="正在檢查 ADB 連線")

        tk.Label(
            root, textvariable=self.status_var, bg=BG, fg=TEXT_MAIN,
            font=("Microsoft JhengHei UI", 12, "bold"), anchor="w"
        ).pack(fill="x", padx=24, pady=(24, 12))

        self.progress = ModernProgressBar(root, width=316, height=10)
        self.progress.pack(padx=24)
        self.progress.start()

        tk.Label(
            root, textvariable=self.detail_var, bg=BG, fg=TEXT_SUB,
            font=("Microsoft JhengHei UI", 9), anchor="w"
        ).pack(fill="x", padx=24, pady=(10, 0))

        threading.Thread(target=self.run_task, daemon=True).start()

    def ui(self, status=None, detail=None, mode=None, value=None, maximum=None):
        def _update():
            if status is not None:
                self.status_var.set(status)
            if detail is not None:
                self.detail_var.set(detail)
            if mode == "indeterminate":
                self.progress.start()
            elif mode == "determinate":
                self.progress.set_progress(value or 0, maximum or 1)

        self.root.after(0, _update)

    def run_task(self):
        try:
            adb_bin = get_adb_bin()
            serial = find_device(adb_bin)

            shutil.rmtree(OUT_DIR, ignore_errors=True)
            os.makedirs(SAVE_DIR, exist_ok=True)
            os.makedirs(OUT_DIR, exist_ok=True)

            prev_top = capture(adb_bin, serial)
            top, bot, margin, ref_h, swipe_up, swipe_down = get_layout(prev_top)
            h, w = prev_top.shape[:2]

            self.ui(status="正在回到頂端...", detail=f"裝置 {w}×{h}｜自動上滑對齊中", mode="indeterminate")
            for _ in range(1, MAX_UP_STEPS + 1):
                run_swipe(adb_bin, serial, swipe_up)
                time.sleep(0.25)
                curr_top = capture(adb_bin, serial)
                diff = np.abs(
                    curr_top[top:-bot].astype(np.int16) - prev_top[top:-bot].astype(np.int16)
                ).mean()
                if diff < 1.5:
                    break
                prev_top = curr_top
            time.sleep(0.3)

            frames = []
            self.ui(status="正在截取畫面...", detail="準備截取第 1 張", mode="indeterminate")
            for i in range(1, MAX_FRAMES + 1):
                p = os.path.join(OUT_DIR, f"part_{i:02d}.png")
                img = capture(adb_bin, serial, p)
                if frames:
                    diff = np.abs(
                        img[top:-bot].astype(np.int16) - frames[-1][top:-bot].astype(np.int16)
                    ).mean()
                    if diff < 1.5:
                        break
                frames.append(img)
                self.ui(detail=f"已截取第 {i} 張")
                run_swipe(adb_bin, serial, swipe_down)
                time.sleep(0.4)

            if not frames:
                raise RuntimeError("沒有截到任何畫面")

            total_steps = max(len(frames) - 1, 1)
            self.ui(status="正在拼接長截圖...", detail=f"0 / {total_steps}", mode="determinate", value=0, maximum=total_steps)

            parts = [frames[0][:-bot - margin]]
            warn_count = 0
            for idx in range(1, len(frames)):
                prev_c = frames[idx - 1][top:-bot]
                curr_c = frames[idx][top:-bot]

                ref = prev_c[-(margin + ref_h):-margin]
                res = cv2.matchTemplate(curr_c, ref, cv2.TM_SQDIFF_NORMED)
                min_val, _, min_loc, _ = cv2.minMaxLoc(res)
                match_y = min_loc[1]

                start_y = match_y + ref_h
                if idx < len(frames) - 1:
                    parts.append(curr_c[start_y:-margin])
                else:
                    parts.append(curr_c[start_y:])

                if min_val > 0.08:
                    warn_count += 1
                self.ui(
                    detail=f"拼接進度：{idx} / {total_steps}（{int(idx / total_steps * 100)}%）",
                    mode="determinate",
                    value=idx,
                    maximum=total_steps,
                )

            timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")
            out = cv2.cvtColor(np.vstack(parts), cv2.COLOR_BGR2RGB)
            out_path = os.path.join(SAVE_DIR, f"{timestamp}.png")
            Image.fromarray(out).save(out_path)

            msg = f"已儲存：{timestamp}.png"
            if warn_count:
                msg += f"（{warn_count} 段誤差偏大）"
            self.ui(status="完成！", detail=msg, mode="determinate", value=1, maximum=1)
            os.startfile(out_path)
            self.root.after(1100, self.root.destroy)

        except Exception as e:
            def _err():
                self.progress.stop()
                messagebox.showerror("ADB 長截圖失敗", f"{e}\n\n請確認手機已連線並停在目標頁面。")
                self.root.destroy()

            self.root.after(0, _err)


if __name__ == "__main__":
    ensure_icon()
    root = tk.Tk()
    LongShotApp(root)
    root.mainloop()