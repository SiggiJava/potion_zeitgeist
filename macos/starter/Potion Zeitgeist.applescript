-- Potion Zeitgeist for macOS: starts the app in Docker and opens it in the
-- browser. When it already runs, offers to open it, back it up, update it or
-- stop it.
--
-- macos/build-starter.sh compiles this file into "Potion Zeitgeist.app". The
-- work is done by potion-zeitgeist.sh in the app's Resources folder; this
-- script only shows the progress and the dialogs. All texts come from that
-- script, in German or English after the language of the Mac, so this file
-- stays plain ASCII.

global helper, appTitle

on run
	if (user locale of (system info)) starts with "de" then
		set langCode to "de"
	else
		set langCode to "en"
	end if
	set helper to "PZ_LANG=" & langCode & " /bin/bash " & quoted form of (POSIX path of (path to resource "potion-zeitgeist.sh"))
	-- Check of the built app in CI: runs the helper, writes the result into
	-- the file named by PZ_SELFTEST and quits, without any dialog.
	set selfTestFile to system attribute "PZ_SELFTEST"
	if selfTestFile is not "" then
		do shell script "printf '%s' " & quoted form of (msg("title") & " " & langCode) & " > " & quoted form of selfTestFile
		return
	end if
	try
		set appTitle to msg("title")
		main()
	on error errMsg number errNum
		if errNum is not -128 then showError(errMsg)
	end try
end run

on main()
	set progress total steps to -1
	set progress completed steps to 0
	set progress description to appTitle
	set progress additional description to msg("checking_docker")
	if not dockerReady() then return
	if sh("status") is "running" then
		showMenu()
	else
		set startOutput to runJob("start", "starting_app")
		openApp()
		if startOutput is "first" then
			tell me to display dialog msg("first_start") buttons {msg("ok")} default button 1 with title appTitle with icon note
		else if startOutput is "first-nobackup" then
			tell me to display dialog msg("first_start_nobackup") buttons {msg("ok")} default button 1 with title appTitle with icon caution
		end if
	end if
end main

-- True when Docker answers; starts Docker Desktop when needed. Offers the
-- download and returns false when Docker is not installed.
on dockerReady()
	set checkCode to 0
	set checkMessage to ""
	try
		sh("check")
	on error errMsg number errNum
		if errNum is -128 then error number -128
		set checkCode to errNum
		set checkMessage to errMsg
	end try
	if checkCode is 0 then return true
	if checkCode is 11 then
		try
			runJob("start-engine", "starting_docker")
			return true
		on error errMsg number errNum
			if errNum is not 10 then error errMsg number errNum
		end try
	else if checkCode is not 10 then
		error checkMessage number checkCode
	end if
	-- Docker is not installed.
	hideProgress()
	tell me to display dialog msg("need_docker") buttons {msg("cancel"), msg("get_docker")} default button 2 cancel button 1 with title appTitle with icon caution
	open location "https://www.docker.com/products/docker-desktop/"
	return false
end dockerReady

on showMenu()
	set openItem to msg("menu_open")
	set backupItem to msg("menu_backup")
	set updateItem to msg("menu_update")
	set stopItem to msg("menu_stop")
	hideProgress()
	tell me to set menuChoice to choose from list {openItem, backupItem, updateItem, stopItem} with title appTitle with prompt msg("menu_prompt") default items {openItem} OK button name msg("run") cancel button name msg("close")
	if menuChoice is false then return
	set menuChoice to item 1 of menuChoice
	if menuChoice is openItem then
		openApp()
	else if menuChoice is backupItem then
		set backupFolder to runJob("backup", "backing_up")
		do shell script "open " & quoted form of backupFolder
		hideProgress()
		tell me to display dialog msg("backup_done") buttons {msg("ok")} default button 1 with title appTitle with icon note
	else if menuChoice is updateItem then
		runJob("update", "updating")
		openApp()
		tell me to display dialog msg("update_done") buttons {msg("ok")} default button 1 with title appTitle with icon note
	else if menuChoice is stopItem then
		runJob("stop", "stopping")
		hideProgress()
		tell me to display dialog msg("stop_done") buttons {msg("ok")} default button 1 with title appTitle with icon note
	end if
end showMenu

-- Opens the app in the default browser. Makes the weekly backup first; when
-- that fails the app still opens, with a warning.
on openApp()
	set backupProblem to ""
	try
		runJob("backup-if-due", "backing_up")
	on error errMsg number errNum
		if errNum is -128 then error number -128
		set backupProblem to errMsg
	end try
	open location (sh("url"))
	hideProgress()
	if backupProblem is not "" then
		tell me to display dialog msg("backup_warning") & return & return & backupProblem buttons {msg("ok")} default button 1 with title appTitle with icon caution
	end if
end openApp

on showError(errText)
	try
		hideProgress()
		if errText is "" or errText starts with "The command exited" then set errText to msg("err_unknown")
		set logItem to msg("show_log")
		tell me to set pressedButton to button returned of (display dialog errText buttons {logItem, msg("ok")} default button 2 with title msg("error_title") with icon stop)
		if pressedButton is logItem then do shell script "open -a Console " & quoted form of (sh("log-path"))
	end try
end showError

-- Runs an action of the helper in the background and waits for it, so the
-- progress window stays responsive (and its Stop button works). Returns the
-- action's output; raises an error with the action's message and exit status
-- when it fails.
on runJob(jobAction, textKey)
	set progress total steps to -1
	set progress description to appTitle
	set progress additional description to msg(textKey)
	set jobFolder to sh("job-start " & jobAction)
	repeat
		delay 0.5
		set jobOutput to sh("job-check " & quoted form of jobFolder)
		if jobOutput is not "@running" then exit repeat
	end repeat
	return jobOutput
end runJob

on hideProgress()
	set progress total steps to 0
	set progress completed steps to 0
	set progress description to ""
	set progress additional description to ""
end hideProgress

on sh(args)
	return do shell script helper & " " & args
end sh

on msg(textKey)
	return sh("msg " & textKey)
end msg
