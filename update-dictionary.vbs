' Runs the daily dictionary update (update_dictionary_terms.py) in WSL with no console
' window. Python is only needed inside WSL. An optional first argument names the WSL
' distribution; without it the default one is used. Paths follow this file's folder.
Set fso = CreateObject("Scripting.FileSystemObject")
appDir = fso.GetParentFolderName(WScript.ScriptFullName)
script = "/mnt/" & LCase(Left(appDir, 1)) & Replace(Mid(appDir, 3), "\", "/") & "/update_dictionary_terms.py"
distro = ""
If WScript.Arguments.Count > 0 Then distro = "-d " & WScript.Arguments(0) & " "
Set shell = CreateObject("WScript.Shell")
wsl = shell.ExpandEnvironmentStrings("%SystemRoot%\System32\wsl.exe")
WScript.Quit shell.Run("""" & wsl & """ " & distro & "-- python3 """ & script & """", 0, True)
