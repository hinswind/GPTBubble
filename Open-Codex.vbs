Option Explicit
Dim shell, fs, folder, runner, pwsh, command, nativePath
Set shell = CreateObject("WScript.Shell")
Set fs = CreateObject("Scripting.FileSystemObject")
folder = fs.GetParentFolderName(WScript.ScriptFullName)
nativePath = fs.BuildPath(folder, "GPTBubble.exe")
If fs.FileExists(nativePath) Then
    command = Chr(34) & nativePath & Chr(34)
    If WScript.Arguments.Count > 0 Then
        If LCase(WScript.Arguments(0)) <> "check" Then WScript.Quit 2
        WScript.Quit shell.Run(command & " --check", 0, True)
    End If
    WScript.Quit shell.Run(command & " --open", 0, True)
End If
runner = fs.BuildPath(folder, "Start-CodexPage.ps1")
pwsh = "C:\Program Files\PowerShell\7\pwsh.exe"
command = Chr(34) & pwsh & Chr(34) & " -NoLogo -NoProfile -STA -WindowStyle Hidden -File " & Chr(34) & runner & Chr(34)
If WScript.Arguments.Count > 0 Then
    If LCase(WScript.Arguments(0)) <> "check" Then WScript.Quit 2
    command = command & " -CheckOnly"
End If
WScript.Quit shell.Run(command, 0, True)
