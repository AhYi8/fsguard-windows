Option Explicit

Dim shell, fso, baseDir, dataDir, fsGuardPs1, queuePath, lockPath, action, target
Set shell = CreateObject("WScript.Shell")
Set fso = CreateObject("Scripting.FileSystemObject")

If WScript.Arguments.Count < 2 Then WScript.Quit 1
action = LCase(Trim(WScript.Arguments(0)))
target = Trim(WScript.Arguments(1))
If action = "" Or target = "" Then WScript.Quit 1

baseDir = fso.GetParentFolderName(WScript.ScriptFullName)
dataDir = shell.Environment("Process")("FOLDERGUARD_DATA_DIR")
If dataDir = "" Then dataDir = baseDir

fsGuardPs1 = baseDir & "\fs-guard.ps1"
queuePath  = dataDir & "\menu-queue.log"
lockPath   = dataDir & "\menu-queue.lock"

Function AppendUtf8Line(filePath, lineText)
  Dim tries, st
  AppendUtf8Line = False
  For tries = 1 To 20
    On Error Resume Next
    Err.Clear
    Set st = CreateObject("ADODB.Stream")
    st.Type = 2
    st.Charset = "utf-8"
    st.Open
    If fso.FileExists(filePath) Then
      st.LoadFromFile filePath
      st.Position = st.Size
    End If
    st.WriteText lineText & vbCrLf
    st.SaveToFile filePath, 2
    st.Close
    Set st = Nothing
    If Err.Number = 0 Then
      AppendUtf8Line = True
      Exit Function
    End If
    On Error GoTo 0
    WScript.Sleep 30
  Next
End Function

Function ReadAndClearUtf8Queue(filePath)
  Dim tries, st, txt
  ReadAndClearUtf8Queue = ""
  For tries = 1 To 20
    On Error Resume Next
    Err.Clear
    If Not fso.FileExists(filePath) Then
      ReadAndClearUtf8Queue = ""
      Exit Function
    End If
    Set st = CreateObject("ADODB.Stream")
    st.Type = 2
    st.Charset = "utf-8"
    st.Open
    st.LoadFromFile filePath
    txt = st.ReadText(-1)
    st.Close
    Set st = Nothing
    If Err.Number = 0 Then
      Set st = CreateObject("ADODB.Stream")
      st.Type = 2
      st.Charset = "utf-8"
      st.Open
      st.WriteText ""
      st.SaveToFile filePath, 2
      st.Close
      Set st = Nothing
      ReadAndClearUtf8Queue = txt
      Exit Function
    End If
    On Error GoTo 0
    WScript.Sleep 30
  Next
End Function

Function ReadUtf8File(filePath)
  Dim st
  ReadUtf8File = ""
  If Not fso.FileExists(filePath) Then Exit Function
  On Error Resume Next
  Set st = CreateObject("ADODB.Stream")
  st.Type = 2
  st.Charset = "utf-8"
  st.Open
  st.LoadFromFile filePath
  ReadUtf8File = st.ReadText(-1)
  st.Close
  Set st = Nothing
  On Error GoTo 0
End Function

Function TryAcquireLock(lp)
  Dim lf, f
  TryAcquireLock = False
  If fso.FileExists(lp) Then
    On Error Resume Next
    Set f = fso.GetFile(lp)
    If Err.Number = 0 Then
      If DateDiff("s", f.DateLastModified, Now) > 30 Then
        fso.DeleteFile lp, True
      End If
    End If
    Set f = Nothing
    On Error GoTo 0
  End If
  On Error Resume Next
  Err.Clear
  Set lf = fso.CreateTextFile(lp, False)
  If Err.Number = 0 Then
    lf.WriteLine Now
    lf.Close
    Set lf = Nothing
    TryAcquireLock = True
  End If
  On Error GoTo 0
End Function

Call AppendUtf8Line(queuePath, action & vbTab & target)

If Not TryAcquireLock(lockPath) Then
  WScript.Quit 0
End If

WScript.Sleep 800

Dim rawQueue, lines, i, parts, act, pth, seen, key
Dim groups
Set seen = CreateObject("Scripting.Dictionary")
Set groups = CreateObject("Scripting.Dictionary")

rawQueue = ReadAndClearUtf8Queue(queuePath)
lines = Split(Replace(rawQueue, vbCrLf, vbLf), vbLf)

For i = 0 To UBound(lines)
  Dim ln
  ln = Trim(lines(i))
  If ln <> "" Then
    parts = Split(ln, vbTab, 2)
    If UBound(parts) = 1 Then
      act = LCase(Trim(parts(0)))
      pth = Trim(parts(1))
      If act <> "" And pth <> "" Then
        key = act & "|" & LCase(pth)
        If Not seen.Exists(key) Then
          seen.Add key, True
          If Not groups.Exists(act) Then
            Set groups(act) = CreateObject("Scripting.Dictionary")
          End If
          groups(act).Add groups(act).Count, pth
        End If
      End If
    End If
  End If
Next

Dim totalOk, totalFail, failList, okActions
totalOk = 0
totalFail = 0
failList = ""
okActions = ""

Dim actKey, pathDict, idx, argsStr, tmpOut, cmd, rc, outText, outLines, ol, oLine
For Each actKey In groups.Keys
  Set pathDict = groups(actKey)
  argsStr = ""
  For idx = 0 To pathDict.Count - 1
    argsStr = argsStr & " """ & pathDict(idx) & """"
  Next

  tmpOut = shell.ExpandEnvironmentStrings("%TEMP%") & "\fg_menu_" & Year(Now) & Month(Now) & Day(Now) & Hour(Now) & Minute(Now) & Second(Now) & "_" & actKey & ".txt"
  cmd = "cmd.exe /c chcp 65001>nul & powershell.exe -NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File """ & fsGuardPs1 & """ " & actKey & argsStr & " > """ & tmpOut & """ 2>&1"
  rc = shell.Run(cmd, 0, True)
  outText = ReadUtf8File(tmpOut)
  On Error Resume Next
  If fso.FileExists(tmpOut) Then fso.DeleteFile tmpOut, True
  On Error GoTo 0

  Dim grpOk, grpFail
  grpOk = 0
  grpFail = 0
  outLines = Split(Replace(outText, vbCrLf, vbLf), vbLf)
  For Each ol In outLines
    oLine = Trim(ol)
    If Left(oLine, 3) = "成功 " Then
      grpOk = grpOk + 1
    ElseIf Left(oLine, 3) = "失败 " Then
      grpFail = grpFail + 1
      failList = failList & vbCrLf & "  - " & oLine
    End If
  Next
  If grpOk = 0 And grpFail = 0 Then
    If rc = 0 Then
      grpOk = pathDict.Count
    Else
      grpFail = pathDict.Count
      failList = failList & vbCrLf & "  - [" & actKey & "] 退出码 " & rc
    End If
  End If
  totalOk = totalOk + grpOk
  totalFail = totalFail + grpFail
  If okActions <> "" Then okActions = okActions & ", "
  okActions = okActions & actKey
Next

On Error Resume Next
If fso.FileExists(lockPath) Then fso.DeleteFile lockPath, True
On Error GoTo 0

Dim summaryMsg, iconStyle
summaryMsg = "操作（" & okActions & "）完成：成功 " & totalOk & " 项，失败 " & totalFail & " 项。"
If failList <> "" Then
  summaryMsg = summaryMsg & vbCrLf & vbCrLf & "失败明细：" & failList
  iconStyle = 48
Else
  iconStyle = 64
End If

Dim noMsgBox
noMsgBox = shell.Environment("Process")("FS_GUARD_MENU_NO_MSGBOX")
If noMsgBox = "1" Then
  Dim sumFile, sSt
  sumFile = dataDir & "\menu-last-summary.txt"
  On Error Resume Next
  Set sSt = CreateObject("ADODB.Stream")
  sSt.Type = 2
  sSt.Charset = "utf-8"
  sSt.Open
  sSt.WriteText summaryMsg
  sSt.SaveToFile sumFile, 2
  sSt.Close
  Set sSt = Nothing
  On Error GoTo 0
Else
  MsgBox summaryMsg, iconStyle, "FolderGuard"
End If

If totalFail > 0 Then
  WScript.Quit 1
Else
  WScript.Quit 0
End If
