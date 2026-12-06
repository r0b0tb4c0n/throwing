#NoEnv
#Persistent
#SingleInstance Force
SendMode Input

; ===== CONFIG =====
numPresses := 4        ; presses per cycle
minGap     := 1000      ; ms, minimum random gap between presses
maxGap     := 1500     ; ms, maximum random gap between presses
holdTime   := 50       ; ms, how long Space is held down
endSecond  := 58       ; sequence must be finished by this many seconds after cycle start
cycleLen   := 59       ; seconds per cycle
; ==================

running := false
presses := 0
cycles := 0

; Relaunched by F5 with "go": start right away with freshly loaded config
if (A_Args[1] = "go")
{
    running := true
    SetTimer, RunCycle, -1
}
return

F5::
    if (running)
        return
    ; Relaunch so the saved .ahk is re-read, then auto-start
    Run, "%A_AhkPath%" "%A_ScriptFullPath%" go
    ExitApp
return

F6::
    running := false
    SetTimer, RunCycle, Off
    ToolTip
return

RunCycle:
    ; Worst case: every gap is maxGap, plus the hold on the last press
    worstCase := (numPresses - 1) * maxGap + holdTime
    startOffset := endSecond * 1000 - worstCase
    scriptStart := A_TickCount
    cycle := 0

    while (running)
    {
        target := scriptStart + (cycle * cycleLen * 1000) + startOffset

        ; Wait until the start time for this cycle, with a countdown
        while (running && A_TickCount < target)
        {
            remaining := Round((target - A_TickCount) / 1000)
            ToolTip, Next cycle in %remaining%s`nPresses this cycle: %presses%/%numPresses%`nCycles completed: %cycles%, 10, 10
            Sleep, 50
        }
        if (!running)
            break

        Loop, %numPresses%
        {
            if (!running)
                break

            Send, {Space down}
            Sleep, %holdTime%
            Send, {Space up}
            presses++
            ToolTip, Pressing now...`nPresses this cycle: %presses%/%numPresses%`nCycles completed: %cycles%, 10, 10

            if (A_Index < numPresses)
            {
                Random, delay, %minGap%, %maxGap%
                endWait := A_TickCount + delay
                while (running && A_TickCount < endWait)
                    Sleep, 10
            }
        }

        if (running)
        {
            cycles++
            presses := 0
        }
        cycle++
    }
    running := false
    ToolTip
return
