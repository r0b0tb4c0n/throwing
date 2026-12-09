#NoEnv
#Persistent
#SingleInstance Force
SendMode Input
CoordMode, Pixel, Screen
CoordMode, Mouse, Screen
CoordMode, ToolTip, Screen
DllCall("SetThreadDpiAwarenessContext", "ptr", -3, "ptr")

; ===== CONFIG =====
ocrDebug := false        ; true = write ocr_debug.txt and ocr_capture.png
ocrLog   := A_ScriptDir "\ocr_debug.txt"

numPresses   := 5
countPresses := 4        ; presses that count toward cycle-length adjustment (the XP rate uses all presses)
minGap       := 750      ; ms
maxGap       := 1250     ; ms
holdTime     := 50       ; ms Space is held
initEndSec   := 59       ; first cycle: presses done by this second
initCycleLen := 60       ; starting seconds per cycle (adjusted automatically)
minXP        := 75       ; a reading at or below this counts as a low hit
maxLowHits   := 3        ; stop after this many low/unreadable readings in a row

; dynamic cycle length (XP per second since the last collection is measured below)
targetXP    := 575       ; aim for this average (corrected for press 3/4 timing)
capXP       := 600       ; at or above this the reading is capped (XP was lost)
initRate    := 9.40      ; starting XP/sec until enough good readings are collected
msPerXP     := 1000 / initRate   ; ms per XP (updated automatically)
gain        := 0.5       ; fraction of the error corrected per cycle
deadband    := 3         ; ignore errors this small (XP)
maxStep     := 500       ; most ms to change the cycle length per cycle
capStep     := 500       ; ms to shorten the cycle after a capped reading
minCycleLen := 55        ; seconds, lower limit
maxCycleLen := 65        ; seconds, upper limit

; measured XP rate (rolling window, outliers dropped)
rateWindow  := 10        ; number of cycles kept
rateTol     := 0.5       ; drop entries more than this far (XP/s) from the median
minGood     := 5         ; good entries needed before msPerXP is adjusted

; paw pad detection (change-based, so the color can match the UI)
prefsFile  := A_MyDocuments "\My Games\Fallout 76\Fallout76Prefs.ini"
padColor   := LoadPadColor(prefsFile, 0xF7F2B8)          ; fallback if the file/keys are missing
padVar     := 50
padW       := 13        ; sampled block, kept inside the 17x7 pad
padH       := 5
padFX      := 0.551     ; top-left of the sampled block, fraction of client area
padFY      := 0.880
jumpNeeded := 0.6       ; score must rise this much above the baseline
xpTimeout  := 1000      ; ms after last press to keep looking for the paw

; number box, relative to the pad block's top-left pixel (fractions of client area)
numOffFX := 0.047
numOffFY := -0.0132
numFW    := 0.029
numFH    := 0.024
; ==================

running     := false
presses     := 0
cycles      := 0
lastXP      := 0
lastPresses := 0
lowHits     := 0
pawFound    := false
pawTick     := 0
cycleXP     := ""
pawBitmap   := 0
baseScore   := 0
maxScore    := 0
cycleMs     := Round(initCycleLen * 1000)
effLen      := Round(cycleMs / 1000, 2)
rateXP      := []        ; XP of each sample in the window
rateMs      := []        ; ms between paws for each sample
xpRateTxt   := initRate "/s (learning)"

pToken := Gdip_Startup()
if (!pToken)
{
    MsgBox, GDI+ failed to start
    ExitApp
}
OnExit, GdipExit

; F5 relaunches the script with "go" so the edited config gets re-read
arg1 = %1%
if (arg1 = "go")
{
    running := true
    SetTimer, RunCycle, -1
}
return   ; ===== end of auto-execute section =====


; ===================== HOTKEYS =====================
F5::
    if (running)
        return
    Run, "%A_AhkPath%" /restart "%A_ScriptFullPath%" go
    ExitApp
return

F6::
    StopAll()
return


; ===================== MAIN LOOP =====================
RunCycle:
    worstCase    := (numPresses - 1) * maxGap + holdTime
    startOffset  := Max(0, Round(initEndSec * 1000) - worstCase)
    cycleMs      := Round(initCycleLen * 1000)
    minCycleMs   := Round(minCycleLen * 1000)
    maxCycleMs   := Round(maxCycleLen * 1000)
    effLen       := Round(cycleMs / 1000, 2)
    target       := A_TickCount + startOffset   ; first cycle's start
    lastPawTick  := 0
    lastPawDelay := ""                          ; ms from last cycle's start to its paw
    skipAdjust   := true                        ; first reading: time since last collection unknown
    rateXP       := []
    rateMs       := []
    xpRateTxt    := initRate "/s (learning)"
    msPerXP      := 1000 / initRate
    rateRef      := false                       ; true when the last paw (collection) was seen
    lowHits      := 0

    while (running)
    {
        ; ---- countdown ----
        while (running && A_TickCount < target)
        {
            remaining := Round((target - A_TickCount) / 1000)
            ToolTip, Next cycle in %remaining%s`nPresses this cycle: %presses%/%numPresses%`nCycles completed: %cycles%`nPresses last cycle: %lastPresses%`nXP from last cycle: %lastXP%`nCycle length: %effLen%s`nXP rate: %xpRateTxt%, 10, 10
            Sleep, 50
        }
        if (!running)
            break

        cycleStart := target          ; scheduled start of this cycle

        pawFound  := false
        pawTick   := 0
        cycleXP   := ""
        pawBitmap := 0
        maxScore  := 0
        if (ocrDebug)
        {
            t := A_TickCount
            baseScore := PadScore()
            FileAppend, % A_Hour ":" A_Min ":" A_Sec " | scan ms: " (A_TickCount - t) "`n", %ocrLog%
        }
        else
            baseScore := PadScore()

        ; ---- presses, watching for the paw between them ----
        Loop, %numPresses%
        {
            if (!running)
                break
            Send, {Space down}
            Sleep, %holdTime%
            Send, {Space up}
            presses++
            ToolTip, Pressing now`nPresses this cycle: %presses%/%numPresses%`nCycles completed: %cycles%`nPresses last cycle: %lastPresses%`nXP from last cycle: %lastXP%`nCycle length: %effLen%s`nXP rate: %xpRateTxt%, 10, 10

            if (A_Index < numPresses)
            {
                ; random gap for THIS press, measured from the key release
                Random, gap, %minGap%, %maxGap%
                nextPressTick := A_TickCount + gap

                ; watch for the paw until the gap is over (stops early if found)
                WaitWatch(nextPressTick)

                ; paw found in this gap: read it now and skip the remaining presses
                if (running && pawFound)
                {
                    ToolTip, Paw found - reading XP`nPresses this cycle: %presses%/%numPresses%`nCycles completed: %cycles%`nPresses last cycle: %lastPresses%`nXP from last cycle: %lastXP%`nCycle length: %effLen%s`nXP rate: %xpRateTxt%, 10, 10
                    cycleXP := ReadXPFromBitmap(pawBitmap)
                    pawBitmap := 0
                    break
                }

                WaitUntil(nextPressTick)
            }
        }
        if (!running)
            break

        ; ---- paw not seen yet: keep looking up to xpTimeout after the last press ----
        if (!pawFound)
        {
            ToolTip, Looking for paw`nPresses this cycle: %presses%/%numPresses%`nCycles completed: %cycles%`nPresses last cycle: %lastPresses%`nXP from last cycle: %lastXP%`nCycle length: %effLen%s`nXP rate: %xpRateTxt%, 10, 10
            endLook := A_TickCount + xpTimeout
            while (running && !pawFound && A_TickCount < endLook)
                WaitWatch(A_TickCount + 100)
        }
        if (!running)
            break

        if (!pawFound)
        {
            ; still no paw after the full timeout: record it and keep going
            if (ocrDebug)
                FileAppend, % A_Hour ":" A_Min ":" A_Sec " | paw NOT found, base=" baseScore " max=" maxScore " last=" PadScore() "`n", %ocrLog%
            lastXP       := "not found"
            skipAdjust   := true      ; next interval is uncertain
            lastPawDelay := ""
            rateRef      := false     ; collection time unknown, next interval can't be measured
        }
        else
        {
            ; ---- paw found after the last press: OCR here ----
            if (pawBitmap)
            {
                ToolTip, Reading XP`nPresses this cycle: %presses%/%numPresses%`nCycles completed: %cycles%`nPresses last cycle: %lastPresses%`nXP from last cycle: %lastXP%`nCycle length: %effLen%s`nXP rate: %xpRateTxt%, 10, 10
                cycleXP := ReadXPFromBitmap(pawBitmap)
                pawBitmap := 0
            }

            xpState := CheckXP(cycleXP)
            if (xpState < 0)
                return

            if (xpState = 0)
            {
                ; low/unreadable reading: keep running, but don't use it for timing or the rate
                if (ocrDebug)
                    FileAppend, % A_Hour ":" A_Min ":" A_Sec " | low/unreadable XP=" cycleXP " hit " lowHits "/" maxLowHits "`n", %ocrLog%
                skipAdjust   := true
                lastPawDelay := ""
                rateRef      := false
                lastPawTick  := pawTick
            }
            else
            {
                ; ---- adjust the cycle length from the XP reading ----
                interval := lastPawTick ? Round((pawTick - lastPawTick) / 1000, 2) : "n/a"
                pawDelay := pawTick - cycleStart
                counted  := (presses <= countPresses)

                ; ---- measured XP rate: any paw (press 1-5) measured from a seen paw, uncapped ----
                if (rateRef && lastPawTick && cycleXP < capXP)
                    AddRateSample(cycleXP, pawTick - lastPawTick)

                adjXP := cycleXP
                shift := 0
                if (counted)
                {
                    ; remove the press 3/4 (and random gap) difference between this paw and the last
                    if (lastPawDelay != "")
                        adjXP := cycleXP - Round((pawDelay - lastPawDelay) / msPerXP)
                    if (!skipAdjust)
                    {
                        if (cycleXP >= capXP)
                            shift := -capStep                       ; capped: real time unknown, shorten
                        else
                        {
                            err := targetXP - adjXP
                            if (Abs(err) > deadband)
                                shift := Min(maxStep, Max(-maxStep, Round(err * msPerXP * gain)))
                        }
                        if (shift != 0)
                        {
                            cycleMs := Min(maxCycleMs, Max(minCycleMs, cycleMs + shift))
                            effLen  := Round(cycleMs / 1000, 2)
                        }
                    }
                }
                if (ocrDebug)
                    FileAppend, % A_Hour ":" A_Min ":" A_Sec " | pawPress=" presses (counted ? "" : " (IGNORED)") " XP=" cycleXP " adjXP=" adjXP " pawDelay=" pawDelay " lastDelay=" lastPawDelay " sinceLastPaw=" interval "s shift=" shift " ms cycleLen=" effLen (skipAdjust ? " (no adjust)" : "") " rate=" xpRateTxt " msPerXP=" Round(msPerXP, 1) "`n", %ocrLog%
                if (counted)
                {
                    skipAdjust   := false
                    lastPawDelay := pawDelay
                }
                else
                {
                    ; a press-5 paw is off-pattern: the next cycle's interval is measured from it,
                    ; so don't use that reading either
                    skipAdjust   := true
                    lastPawDelay := ""
                }
                rateRef := true
                lastPawTick := pawTick
            }
        }

        ; ---- cycle done: schedule the next one from this one's start ----
        cycles++
        lastPresses := presses
        presses := 0
        target += cycleMs
        if (target < A_TickCount)
            target := A_TickCount
    }
    running := false
return


; ===================== FUNCTIONS =====================
StopAll(clearTip := true) {
    global running, pawBitmap
    running := false
    SetTimer, RunCycle, Off
    if (pawBitmap) {
        Gdip_DisposeImage(pawBitmap)
        pawBitmap := 0
    }
    if (clearTip)
        ToolTip
}

; Same tooltip as the countdown, but the countdown line says Stopped
ShowStopped() {
    global presses, numPresses, cycles, lastXP, effLen, lastPresses, xpRateTxt
    ToolTip, Next cycle: Stopped`nPresses this cycle: %presses%/%numPresses%`nCycles completed: %cycles%`nPresses last cycle: %lastPresses%`nXP from last cycle: %lastXP%`nCycle length: %effLen%s`nXP rate: %xpRateTxt%, 10, 10
}

; Adds one cycle to the window, drops outliers, updates the rate and msPerXP
AddRateSample(xp, ms) {
    global rateXP, rateMs, rateWindow, xpRateTxt, msPerXP, rateTol, minGood
    if (ms <= 0)
        return
    rateXP.Push(xp)
    rateMs.Push(ms)
    while (rateXP.Length() > rateWindow)
    {
        rateXP.RemoveAt(1)
        rateMs.RemoveAt(1)
    }

    n := rateXP.Length()
    rates := []
    Loop, %n%
        rates.Push(rateXP[A_Index] / (rateMs[A_Index] / 1000))

    ; with 3+ entries, keep only the ones near the median
    med := (n >= 3) ? Median(rates) : ""
    totXP := 0, totMs := 0, good := 0
    Loop, %n%
    {
        if (med = "" || Abs(rates[A_Index] - med) <= rateTol)
        {
            totXP += rateXP[A_Index]
            totMs += rateMs[A_Index]
            good++
        }
    }
    if (totMs <= 0)
        return
    rate := totXP / (totMs / 1000)

    if (good >= minGood)
    {
        msPerXP := 1000 / rate
        status := ""
    }
    else
        status := " (learning)"

    xpRateTxt := Format("{:.2f}", rate) "/s" status
}

; Median of an array of numbers
Median(arr) {
    s := ""
    for i, v in arr
        s .= v "`n"
    s := RTrim(s, "`n")
    Sort, s, N
    vals := StrSplit(s, "`n")
    n := vals.Length()
    if (n & 1)
        return vals[(n + 1) // 2]
    return (vals[n // 2] + vals[n // 2 + 1]) / 2
}

; Wait until endTick while checking for the paw. Grabs the number area the first
; time the paw shows up and returns right away (the caller does the OCR).
WaitWatch(endTick) {
    global running, pawFound, pawTick, pawBitmap, ocrLog, ocrDebug, baseScore, jumpNeeded, maxScore, presses
    while (running && A_TickCount < endTick)
    {
        if (!pawFound)
        {
            score := PadScore()
            if (score > maxScore)
                maxScore := score
            if (score >= baseScore + jumpNeeded || score >= 0.6)
            {
                pawTick := A_TickCount
                PadPos(px, py)
                pawBitmap := CaptureXP(px, py)
                pawFound := true
                if (ocrDebug)
                    FileAppend, % A_Hour ":" A_Min ":" A_Sec " | paw found on press " presses " at " px "," py " | base=" baseScore " score=" score " max=" maxScore "`n", %ocrLog%
                return
            }
        }
        Sleep, 30
    }
}

; Wait until targetTick. Returns immediately if it has already passed.
WaitUntil(targetTick) {
    global running
    while (running && A_TickCount < targetTick)
        Sleep, 10
}

; Saves the reading. Returns 1 = good, 0 = low/unreadable (keep going), -1 = stop
CheckXP(xp) {
    global minXP, lastXP, lowHits, maxLowHits
    if (xp = "" || xp <= minXP)
    {
        lowHits++
        lastXP := ((xp = "") ? "unreadable" : xp) " (low " lowHits "/" maxLowHits ")"
        if (lowHits >= maxLowHits)
        {
            StopAll(false)      ; keep the tooltip up
            ShowStopped()
            return -1
        }
        return 0
    }
    lowHits := 0                ; good reading resets the count
    lastXP := xp
    return 1
}

GetClient(ByRef cx, ByRef cy, ByRef cw, ByRef ch, hwnd := "") {
    if (hwnd = "")
        WinGet, hwnd, ID, A
    if (!hwnd)
        return false
    VarSetCapacity(rc, 16, 0)
    DllCall("GetClientRect", "Ptr", hwnd, "Ptr", &rc)
    cw := NumGet(rc, 8, "Int"), ch := NumGet(rc, 12, "Int")
    VarSetCapacity(pt, 8, 0)
    DllCall("ClientToScreen", "Ptr", hwnd, "Ptr", &pt)
    cx := NumGet(pt, 0, "Int"), cy := NumGet(pt, 4, "Int")
    return true
}

ColorNear(c, target, var) {
    return Abs((c >> 16) - (target >> 16)) <= var
        && Abs((c >> 8 & 255) - (target >> 8 & 255)) <= var
        && Abs((c & 255) - (target & 255)) <= var
}

; Fraction (0-1) of the sampled block that matches the pad color
PadScore() {
    global padColor, padVar, padW, padH
    if !PadPos(x, y)
        return 0
    pBmp := Gdip_BitmapFromScreen(x "|" y "|" padW "|" padH)
    if (!pBmp)
        return 0
    hits := 0
    Loop, %padH%
    {
        yy := A_Index - 1
        Loop, %padW%
        {
            c := Gdip_GetPixel(pBmp, A_Index - 1, yy) & 0xFFFFFF
            if ColorNear(c, padColor, padVar)
                hits++
        }
    }
    Gdip_DisposeImage(pBmp)
    return hits / (padW * padH)
}

; Top-left screen pixel of the sampled block
PadPos(ByRef px, ByRef py) {
    global padFX, padFY
    if !GetClient(cx, cy, cw, ch)
        return false
    px := cx + Round(cw * padFX), py := cy + Round(ch * padFY)
    return true
}

; Fast screen grab of the number area (no OCR here)
CaptureXP(px, py) {
    global numOffFX, numOffFY, numFW, numFH
    if !GetClient(cx, cy, cw, ch)
        return 0
    numW := Round(cw * numFW), numH := Round(ch * numFH)
    x := px + Round(cw * numOffFX), y := py + Round(ch * numOffFY)
    return Gdip_BitmapFromScreen(x "|" y "|" numW "|" numH)
}

; OCR a bitmap captured by CaptureXP. Frees the bitmap. Returns the number or ""
ReadXPFromBitmap(pBitmap) {
    global ocrLog, ocrDebug
    if (!pBitmap) {
        if (ocrDebug)
            FileAppend, % A_Hour ":" A_Min ":" A_Sec " | no bitmap captured`n", %ocrLog%
        return ""
    }
    numW := Gdip_GetImageWidth(pBitmap), numH := Gdip_GetImageHeight(pBitmap)

    scale := Max(2, Round(120 / numH))
    pad := 30
    sw := numW * scale, sh := numH * scale
    pBig := Gdip_CreateBitmap(sw + pad * 2, sh + pad * 2)
    G := Gdip_GraphicsFromImage(pBig)
    pBrush := Gdip_BrushCreateSolid(0xFFFFFFFF)
    Gdip_FillRectangle(G, pBrush, 0, 0, sw + pad * 2, sh + pad * 2)
    Gdip_DeleteBrush(pBrush)
    Gdip_SetInterpolationMode(G, 7)
    ; inverted grayscale: light text on dark -> dark text on light
    matrix := "-0.48|-0.48|-0.48|0|0"
            . "|-0.94|-0.94|-0.94|0|0"
            . "|-0.18|-0.18|-0.18|0|0"
            . "|0|0|0|1|0"
            . "|1.3|1.3|1.3|0|1"
    Gdip_DrawImage(G, pBitmap, pad, pad, sw, sh, 0, 0, numW, numH, matrix)
    Gdip_DeleteGraphics(G)
    Gdip_DisposeImage(pBitmap)

    if (ocrDebug)
        Gdip_SaveBitmapToFile(pBig, A_ScriptDir "\ocr_capture.png")
    text := OCR(pBig, "eng")
    Gdip_DisposeImage(pBig)

    if (ocrDebug)
        FileAppend, % A_Hour ":" A_Min ":" A_Sec " | " numW "x" numH " | raw [" text "]`n", %ocrLog%

    ; slash handling: extra character (05/70) vs. a 7 misread as slash (05/0)
    plain := RegExReplace(text, "[/\\]")          ; slash removed
    plain := CleanDigits(plain)
    if (StrLen(plain) >= 4)
        text := plain                              ; 05/70 -> 0570
    else
        text := CleanDigits(RegExReplace(text, "[/\\]", "7"))   ; 05/2 -> 0572

    if (StrLen(text) >= 4)
        return SubStr(text, -3) + 0      ; last 4 digits
    if (ocrDebug)
        FileAppend, % A_Hour ":" A_Min ":" A_Sec " | bad length, cleaned [" text "]`n", %ocrLog%
    return ""
}

; lookalike letters -> digits, then keep digits only
CleanDigits(t) {
    t := RegExReplace(t, "[OoUuQD]", "0")
    t := RegExReplace(t, "[lI|!\]\[]", "1")
    t := RegExReplace(t, "[Zz]", "2")
    t := RegExReplace(t, "[Ss]", "5")
    t := RegExReplace(t, "[Bb]", "8")
    return RegExReplace(t, "[^0-9]")
}

; Builds the pad color from the game's EasyRead text color (fractions of 255).
; Returns the fallback if the file or any of the keys can't be read.
LoadPadColor(file, fallback) {
    global ocrDebug, ocrLog
    FileRead, txt, %file%
    if (ErrorLevel) {
        if (ocrDebug)
            FileAppend, % A_Hour ":" A_Min ":" A_Sec " | prefs not found: " file "`n", %ocrLog%
        return fallback
    }
    if !(RegExMatch(txt, "im)^\s*fEasyReadTextColorR\s*=\s*([\d.]+)", r)
      && RegExMatch(txt, "im)^\s*fEasyReadTextColorUniqueG\s*=\s*([\d.]+)", g)
      && RegExMatch(txt, "im)^\s*fEasyReadTextColorB\s*=\s*([\d.]+)", b)) {
        if (ocrDebug)
            FileAppend, % A_Hour ":" A_Min ":" A_Sec " | EasyRead color keys missing, using fallback`n", %ocrLog%
        return fallback
    }
    rr := Min(255, Max(0, Round(r1 * 255)))
    gg := Min(255, Max(0, Round(g1 * 255)))
    bb := Min(255, Max(0, Round(b1 * 255)))
    color := (rr << 16) | (gg << 8) | bb
    if (ocrDebug)
        FileAppend, % A_Hour ":" A_Min ":" A_Sec " | padColor from prefs: " Format("0x{:06X}", color) "`n", %ocrLog%
    return color
}

; ===================== LABELS =====================
GdipExit:
    if (pToken)
        Gdip_Shutdown(pToken)
ExitApp

#Include <Vis2>