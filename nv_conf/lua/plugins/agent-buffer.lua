local OMP_PROFILE = "omp"
-- Share of the editor width the terminal window takes.
local OMP_WIDTH = 0.35

-- Selected omp session (from :PiSessions); nil = newest running omp buffer.
local selected_omp_buf = nil

local function omp_cmd()
	local profile = vim.env.OMP_PROFILE
	if profile and profile ~= "" then
		return { "omp", "--profile", profile }
	end
	return { "omp" }
end

local function pick_omp_buf(want_running)
	local ab = require("agent-buffer")
	local list = {}
	for _, info in ipairs(ab.list()) do
		if info.profile == OMP_PROFILE then
			list[#list + 1] = info
		end
	end

	if selected_omp_buf then
		for _, info in ipairs(list) do
			if info.bufnr == selected_omp_buf then
				if not want_running or info.status == "running" then
					return info.bufnr
				end
			end
		end
	end

	local best_running, best_any
	for _, info in ipairs(list) do
		if not best_any or (info.started_at or 0) > (best_any.started_at or 0) then
			best_any = info
		end
		if info.status == "running" and (not best_running or (info.started_at or 0) > (best_running.started_at or 0)) then
			best_running = info
		end
	end
	if want_running then
		return best_running and best_running.bufnr or nil
	end
	return (best_running and best_running.bufnr) or (best_any and best_any.bufnr)
end

local function find_omp_win(buf)
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		if vim.api.nvim_win_get_buf(win) == buf then
			return win
		end
	end
	return nil
end

local function set_omp_width(win)
	if win and vim.api.nvim_win_is_valid(win) then
		vim.api.nvim_win_set_width(win, math.max(1, math.floor(vim.o.columns * OMP_WIDTH)))
	end
end

local function restore_prev_win(win)
	if win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_get_current_win() ~= win then
		pcall(vim.api.nvim_set_current_win, win)
	end
end

-- A buffer an editor window can show: a real file, not the terminal or another
-- plugin's scratch buffer (nvim-tree, quickfix, ...).
local function usable_buffer(buf)
	return buf
		and buf > 0
		and vim.api.nvim_buf_is_valid(buf)
		and vim.api.nvim_buf_is_loaded(buf)
		and vim.bo[buf].buflisted
		and vim.bo[buf].buftype == ""
		and vim.api.nvim_buf_get_name(buf) ~= ""
end

-- The buffer a window shows and the buffer it showed before it ({ buf }, { alt }).
local function window_buffers(win)
	if not vim.api.nvim_win_is_valid(win) then
		return nil
	end
	return {
		buf = vim.api.nvim_win_get_buf(win),
		alt = vim.api.nvim_win_call(win, function()
			return vim.fn.bufnr("#")
		end),
	}
end

-- The buffer an editor window should show when it cannot keep the one it had:
-- the buffer the window showed before its last one, else the most recently used
-- editor buffer. Nil when the session has nothing left to show.
local function previous_buffer(closed)
	if closed and closed.alt ~= closed.buf and usable_buffer(closed.alt) then
		return closed.alt
	end

	local best
	for _, buf in ipairs(vim.api.nvim_list_bufs()) do
		if usable_buffer(buf) and (not closed or buf ~= closed.buf) then
			local lastused = vim.fn.getbufinfo(buf)[1].lastused
			if not best or lastused >= best.lastused then
				best = { buf = buf, lastused = lastused }
			end
		end
	end
	return best and best.buf
end

-- Split an editor window off the terminal window, so a tab whose only window
-- was the terminal gets a window that is not the terminal.
local function editor_split(agent_win, cmd, buf)
	local win = vim.api.nvim_win_call(agent_win, function()
		vim.cmd(cmd)
		return vim.api.nvim_get_current_win()
	end)
	vim.api.nvim_set_option_value("winbar", vim.go.winbar, { win = win })

	local placeholder = vim.api.nvim_win_get_buf(win)
	vim.bo[placeholder].buflisted = false
	vim.bo[placeholder].bufhidden = "wipe"

	if usable_buffer(buf) then
		vim.api.nvim_win_set_buf(win, buf)
	end
	return win
end

local function open_omp_split(buf)
	vim.cmd("silent keepalt topleft vertical split")
	local win = vim.api.nvim_get_current_win()
	if buf then
		vim.api.nvim_win_set_buf(win, buf)
	end
	set_omp_width(win)
	return win
end

-- Ensure the omp agent exists. With `show`, a hidden omp buffer opens in the
-- left sidebar; with `focus`, the new/opened window keeps focus.
local function ensure_omp(opts)
	opts = opts or {}
	local ab = require("agent-buffer")
	local buf = pick_omp_buf(true)

	if buf then
		local win = find_omp_win(buf)
		if not win and opts.show then
			local prev_win = vim.api.nvim_get_current_win()
			win = open_omp_split(buf)
			if not opts.focus then
				restore_prev_win(prev_win)
			end
		end
		return buf, win, false
	end

	local prev_win = vim.api.nvim_get_current_win()
	local new_buf = ab.open(OMP_PROFILE, {
		smods = { vertical = true, split = "topleft" },
	})
	if not new_buf then
		return nil
	end
	local win = find_omp_win(new_buf) or vim.api.nvim_get_current_win()
	set_omp_width(win)
	if not opts.focus then
		restore_prev_win(prev_win)
	end
	return new_buf, win, true
end

-- Close the terminal window, keeping the terminal buffer (and the omp process)
-- alive.
local function hide_omp(win)
	local tab = vim.api.nvim_win_get_tabpage(win)
	if #vim.api.nvim_tabpage_list_wins(tab) > 1 then
		if not pcall(vim.api.nvim_win_close, win, false) then
			pcall(vim.api.nvim_win_close, win, true)
		end
		return
	end

	local closed = window_buffers(win)
	local editor_win = editor_split(win, "silent keepalt vnew", previous_buffer(closed))
	if not pcall(vim.api.nvim_win_close, win, false) then
		pcall(vim.api.nvim_win_close, win, true)
	end

	if
		vim.api.nvim_win_is_valid(editor_win)
		and vim.api.nvim_win_get_tabpage(editor_win) == vim.api.nvim_get_current_tabpage()
	then
		vim.api.nvim_set_current_win(editor_win)
	end
end

-- Closing an editor window leaves the terminal alone in the tab, where it
-- fills the whole area and loses its sidebar width. Hand the tab a fresh
-- editor window and restore the terminal width.
local function restore_omp_layout(closed)
	vim.schedule(function()
		local buf = pick_omp_buf(false)
		local win = buf and find_omp_win(buf)
		if not win or not vim.api.nvim_win_is_valid(win) then
			return
		end

		local tab = vim.api.nvim_win_get_tabpage(win)
		if #vim.api.nvim_tabpage_list_wins(tab) > 1 then
			return
		end

		local editor_win = editor_split(win, "silent keepalt rightbelow vnew", previous_buffer(closed))
		set_omp_width(win)
		if
			vim.api.nvim_win_is_valid(editor_win)
			and vim.api.nvim_win_get_tabpage(editor_win) == vim.api.nvim_get_current_tabpage()
		then
			vim.api.nvim_set_current_win(editor_win)
		end
		vim.cmd("stopinsert")
	end)
end

local function toggle_omp()
	local buf = pick_omp_buf(false)
	local win = buf and find_omp_win(buf)
	if win then
		hide_omp(win)
		return
	end
	ensure_omp({ show = true, focus = false })
end

-- Show the terminal window (starting the terminal when needed) and focus it.
local function focus_omp()
	local buf, win = ensure_omp({ show = true, focus = true })
	if not buf or not win or not vim.api.nvim_win_is_valid(win) then
		return
	end
	if vim.api.nvim_get_current_win() ~= win then
		vim.api.nvim_set_current_win(win)
	end
	vim.cmd("startinsert")
end

local function jump_to_editor()
	local current_win = vim.api.nvim_get_current_win()
	for _, win in ipairs(vim.api.nvim_list_wins()) do
		if win ~= current_win then
			local buf = vim.api.nvim_win_get_buf(win)
			if vim.bo[buf].buftype ~= "terminal" then
				vim.api.nvim_set_current_win(win)
				return
			end
		end
	end
	vim.notify("Regular editor window not found", vim.log.levels.WARN)
end

local function send_to_omp(message)
	local ab = require("agent-buffer")
	local buf = ensure_omp({ show = false, focus = false })
	if not buf then
		vim.notify("Unable to start omp", vim.log.levels.ERROR)
		return false
	end
	local ok = ab.send(message, { bufnr = buf, submit = true })
	if ok then
		vim.notify("Sent to omp", vim.log.levels.INFO)
	end
	return ok
end

local trim = function(s)
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function current_visual_mode()
	local mode = vim.fn.mode()
	if mode == "v" or mode == "V" or mode == "\22" or mode == "s" or mode == "S" or mode == "\19" then
		return mode
	end
	return nil
end

local function capture_visual_selection(start_pos, end_pos, visual_mode)
	local selection_type = ({
		s = "v",
		S = "V",
		["\19"] = "\22",
	})[visual_mode] or visual_mode
	if selection_type == "" then
		selection_type = "v"
	end

	local ok, lines = pcall(vim.fn.getregion, start_pos, end_pos, {
		type = selection_type,
	})
	if not ok or not lines or #lines == 0 then
		return nil
	end

	local text = table.concat(lines, "\n")
	if text == "" then
		return nil
	end

	return {
		text = text,
		file = vim.fn.expand("%:."),
		start_line = math.min(start_pos[2], end_pos[2]),
		end_line = math.max(start_pos[2], end_pos[2]),
		ft = vim.bo.filetype,
	}
end

local function capture_marks_selection()
	local start_pos = vim.fn.getpos("'<")
	local end_pos = vim.fn.getpos("'>")
	if start_pos[2] == 0 and end_pos[2] == 0 then
		return nil
	end
	return capture_visual_selection(start_pos, end_pos, vim.fn.visualmode())
end

local function selection_from_command_range(args)
	if not args or not args.range or args.range == 0 then
		return nil
	end
	local start_line = math.min(args.line1, args.line2)
	local end_line = math.max(args.line1, args.line2)
	local marks = capture_marks_selection()
	if marks and marks.start_line == start_line and marks.end_line == end_line then
		return marks
	end
	local lines = vim.api.nvim_buf_get_lines(0, start_line - 1, end_line, false)
	local text = table.concat(lines, "\n")
	if text == "" then
		return nil
	end
	return {
		text = text,
		file = vim.fn.expand("%:."),
		start_line = start_line,
		end_line = end_line,
		ft = vim.bo.filetype,
	}
end

-- Capture the visual selection, leave Visual mode and set '< / '> marks.
local function leave_visual_and_capture()
	local mode = current_visual_mode()
	if not mode then
		return nil
	end

	local start_pos = vim.fn.getpos("v")
	local end_pos = vim.fn.getpos(".")
	if start_pos[2] == 0 then
		start_pos = end_pos
	end
	local selection = capture_visual_selection(start_pos, end_pos, mode)
	vim.cmd([[normal! \<Esc>]])
	vim.fn.setpos("'<", start_pos)
	vim.fn.setpos("'>", end_pos)
	return selection
end

local function open_dialog(selection)
	local file = vim.fn.expand("%:p")
	local rel_file = vim.fn.expand("%:.")
	local ft = vim.bo.filetype
	local send_buffer = false
	local source_buf = vim.api.nvim_get_current_buf()
	local buf_lines = vim.api.nvim_buf_get_lines(source_buf, 0, -1, false)

	local file_info = "File: " .. (rel_file ~= "" and rel_file or "(no file)")
	local context_info
	if selection then
		local n = select(2, selection.text:gsub("\n", "")) + 1
		context_info = string.format("Selection: %d lines (%d-%d)", n, selection.start_line, selection.end_line)
	else
		context_info = "Send buffer: [ ] (Tab to toggle)"
	end

	local width = math.min(72, math.floor(vim.o.columns * 0.5))
	local info_height = 2
	local max_input_height = 6
	local gap = 0
	local top_row = math.floor((vim.o.lines - (info_height + 2 + gap + max_input_height + 2)) / 2)
	local col = math.floor((vim.o.columns - width - 2) / 2)

	local accent_hl = vim.api.nvim_get_hl(0, { name = "Function", link = false })
	local normal_hl = vim.api.nvim_get_hl(0, { name = "Normal", link = false })
	local accent_fg = accent_hl.fg
	vim.api.nvim_set_hl(0, "PiNvimBorder", { fg = accent_fg, bg = normal_hl.bg })
	vim.api.nvim_set_hl(0, "PiNvimTitle", { fg = accent_fg, bg = normal_hl.bg })

	local info_buf = vim.api.nvim_create_buf(false, true)
	vim.bo[info_buf].buftype = "nofile"
	vim.api.nvim_buf_set_lines(info_buf, 0, -1, false, {
		" " .. file_info,
		" " .. context_info,
	})
	vim.bo[info_buf].modifiable = false

	local info_win = vim.api.nvim_open_win(info_buf, false, {
		relative = "editor",
		width = width,
		height = info_height,
		row = top_row,
		col = col,
		style = "minimal",
		border = "rounded",
		title = " pi ",
		title_pos = "center",
		zindex = 50,
		noautocmd = true,
		focusable = false,
	})
	vim.wo[info_win].winhl = "NormalFloat:Normal,FloatBorder:PiNvimBorder,FloatTitle:PiNvimTitle"
	vim.wo[info_win].cursorline = false

	local input_buf = vim.api.nvim_create_buf(false, true)
	vim.bo[input_buf].buftype = "nofile"
	vim.bo[input_buf].filetype = "pi-nvim-prompt"
	vim.api.nvim_buf_set_lines(input_buf, 0, -1, false, { "" })

	local input_row = top_row + info_height + 2 + gap
	local input_win = vim.api.nvim_open_win(input_buf, true, {
		relative = "editor",
		width = width,
		height = 1,
		row = input_row,
		col = col,
		style = "minimal",
		border = "rounded",
		title = " prompt ",
		title_pos = "center",
		zindex = 50,
		noautocmd = true,
	})
	vim.wo[input_win].winhl = "NormalFloat:Normal,FloatBorder:PiNvimBorder,FloatTitle:PiNvimTitle"
	vim.wo[input_win].wrap = true

	local function resize_input()
		if not vim.api.nvim_win_is_valid(input_win) then
			return
		end
		local lines = vim.api.nvim_buf_get_lines(input_buf, 0, -1, false)
		local visual_rows = 0
		for _, line in ipairs(lines) do
			visual_rows = visual_rows + math.max(1, math.ceil((#line == 0 and 1 or #line) / width))
		end
		local new_height = math.max(1, math.min(max_input_height, visual_rows))
		vim.api.nvim_win_set_height(input_win, new_height)
		local cursor_line = vim.api.nvim_win_get_cursor(input_win)[1]
		local top_line = math.max(1, cursor_line - new_height + 1)
		vim.api.nvim_win_call(input_win, function()
			vim.fn.winrestview({ topline = top_line })
		end)
	end

	local sel_ns = nil
	if selection and vim.api.nvim_buf_is_valid(source_buf) then
		sel_ns = vim.api.nvim_create_namespace("pi_nvim_selection")
		for lnum = selection.start_line, selection.end_line do
			vim.api.nvim_buf_add_highlight(source_buf, sel_ns, "Visual", lnum - 1, 0, -1)
		end
	end

	vim.cmd("noautocmd startinsert!")

	local closed = false
	local function close()
		if closed then
			return
		end
		closed = true
		vim.cmd("noautocmd stopinsert")
		if sel_ns and vim.api.nvim_buf_is_valid(source_buf) then
			vim.api.nvim_buf_clear_namespace(source_buf, sel_ns, 0, -1)
		end
		pcall(vim.api.nvim_win_close, input_win, true)
		pcall(vim.api.nvim_win_close, info_win, true)
		pcall(vim.api.nvim_buf_delete, input_buf, { force = true })
		pcall(vim.api.nvim_buf_delete, info_buf, { force = true })
	end

	local function update_context()
		if selection then
			return
		end
		local marker = send_buffer and "[x]" or "[ ]"
		local line = " Send buffer: " .. marker .. " (Tab to toggle)"
		vim.bo[info_buf].modifiable = true
		vim.api.nvim_buf_set_lines(info_buf, 1, 2, false, { line })
		vim.bo[info_buf].modifiable = false
	end

	local function send()
		local lines = vim.api.nvim_buf_get_lines(input_buf, 0, -1, false)
		local prompt_text = trim(table.concat(lines, "\n"))
		close()

		local message
		if selection then
			local header = string.format("%s lines %d-%d", selection.file, selection.start_line, selection.end_line)
			if prompt_text == "" then
				message = string.format("Look at this code from %s:\n\n```%s\n%s\n```", header, selection.ft, selection.text)
			else
				message = string.format("%s\n\nFrom %s:\n```%s\n%s\n```", prompt_text, header, selection.ft, selection.text)
			end
		elseif send_buffer and rel_file ~= "" then
			local content = table.concat(buf_lines, "\n")
			if prompt_text == "" then
				message = string.format("Look at this file %s:\n\n```%s\n%s\n```", rel_file, ft, content)
			else
				message = string.format("%s\n\nFile: %s\n```%s\n%s\n```", prompt_text, rel_file, ft, content)
			end
		elseif file ~= "" then
			if prompt_text == "" then
				message = string.format("Look at this file: %s", file)
			else
				message = string.format("File: %s\n\n%s", file, prompt_text)
			end
		else
			if prompt_text == "" then
				vim.notify("Nothing to send", vim.log.levels.WARN)
				return
			end
			message = prompt_text
		end

		send_to_omp(message)
	end

	local kopts = { buffer = input_buf, noremap = true, silent = true }

	vim.keymap.set("i", "<CR>", send, kopts)
	vim.keymap.set({ "i", "n" }, "<Esc>", close, kopts)
	vim.keymap.set({ "i", "n" }, "<C-c>", close, kopts)
	vim.keymap.set({ "i", "n" }, "<Tab>", function()
		if not selection then
			send_buffer = not send_buffer
			update_context()
		end
	end, kopts)

	vim.api.nvim_create_autocmd({ "TextChangedI", "TextChanged" }, {
		buffer = input_buf,
		callback = resize_input,
	})

	vim.api.nvim_create_autocmd("BufLeave", {
		buffer = input_buf,
		once = true,
		callback = function()
			vim.schedule(close)
		end,
	})
end

local function send_file()
	local file = vim.fn.expand("%:p")
	if file == "" then
		vim.notify("No file open", vim.log.levels.WARN)
		return
	end

	local rel = vim.fn.expand("%:.")
	vim.ui.input({ prompt = "Pi prompt (file: " .. rel .. "): " }, function(input)
		if not input then
			return
		end

		local message
		if input == "" then
			message = string.format("Look at this file: %s", file)
		else
			message = string.format("File: %s\n\n%s", file, input)
		end
		send_to_omp(message)
	end)
end

local function send_selection(selection)
	if not selection then
		selection = capture_marks_selection()
	end
	if not selection or selection.text == "" then
		vim.notify("Empty selection", vim.log.levels.WARN)
		return
	end

	vim.ui.input({ prompt = "Pi prompt (selection): " }, function(input)
		if not input then
			return
		end

		local header = string.format("%s lines %d-%d", selection.file, selection.start_line, selection.end_line)
		local message
		if input == "" then
			message = string.format("Look at this code from %s:\n\n```%s\n%s\n```", header, selection.ft, selection.text)
		else
			message = string.format("%s\n\nFrom %s:\n```%s\n%s\n```", input, header, selection.ft, selection.text)
		end
		send_to_omp(message)
	end)
end

local function send_selection_from_mapping()
	local selection = leave_visual_and_capture()
	if not selection then
		vim.notify("Unable to capture visual selection", vim.log.levels.ERROR)
		return
	end
	send_selection(selection)
end

local function send_buffer()
	local lines = vim.api.nvim_buf_get_lines(0, 0, -1, false)
	local content = table.concat(lines, "\n")
	local file = vim.fn.expand("%:.")
	local ft = vim.bo.filetype

	vim.ui.input({ prompt = "Pi prompt (buffer): " }, function(input)
		if not input then
			return
		end

		local message
		if input == "" then
			message = string.format("Look at this file %s:\n\n```%s\n%s\n```", file, ft, content)
		else
			message = string.format("%s\n\nFile: %s\n```%s\n%s\n```", input, file, ft, content)
		end
		send_to_omp(message)
	end)
end

local function omp_prompt()
	vim.ui.input({ prompt = "Pi prompt: " }, function(input)
		if input and input ~= "" then
			send_to_omp(input)
		end
	end)
end

local function format_uptime(started_at)
	if type(started_at) ~= "number" then
		return "?"
	end
	local now = vim.uv and vim.uv.now() or started_at
	local sec = math.max(0, math.floor((now - started_at) / 1000))
	if sec < 60 then
		return sec .. "s"
	end
	local min = math.floor(sec / 60)
	if min < 60 then
		return min .. "m"
	end
	return math.floor(min / 60) .. "h"
end

local function list_sessions()
	local ab = require("agent-buffer")
	local sessions = {}
	for _, info in ipairs(ab.list()) do
		if info.profile == OMP_PROFILE and info.status == "running" then
			sessions[#sessions + 1] = info
		end
	end

	if #sessions == 0 then
		vim.notify("No omp sessions found", vim.log.levels.INFO)
		return
	end

	local target = pick_omp_buf(true)
	local items = {}
	for _, s in ipairs(sessions) do
		local marker = (s.bufnr == target) and "●" or "○"
		items[#items + 1] = string.format(
			"%s %s [job %s, started %s]",
			marker,
			s.cwd or "?",
			tostring(s.job_id or "?"),
			format_uptime(s.started_at)
		)
	end

	vim.ui.select(items, { prompt = "omp sessions:" }, function(choice, idx)
		if not choice or not idx then
			return
		end
		local session = sessions[idx]
		if session then
			selected_omp_buf = session.bufnr
			vim.notify(
				string.format("Switched to omp at %s [job %s]", session.cwd or "?", tostring(session.job_id or "?")),
				vim.log.levels.INFO
			)
		end
	end)
end

local function ping_omp()
	if pick_omp_buf(true) then
		vim.notify("omp is alive! ✓", vim.log.levels.INFO)
	else
		vim.notify("omp is not running", vim.log.levels.WARN)
	end
end

local function setup_commands()
	vim.api.nvim_create_user_command("Pi", function(args)
		open_dialog(selection_from_command_range(args))
	end, { range = true, desc = "Open omp send dialog" })

	vim.api.nvim_create_user_command("PiSend", function()
		omp_prompt()
	end, { desc = "Send a prompt to omp" })

	vim.api.nvim_create_user_command("PiSendFile", function()
		send_file()
	end, { desc = "Send current file to omp with a prompt" })

	vim.api.nvim_create_user_command("PiSendSelection", function(args)
		send_selection(selection_from_command_range(args))
	end, { range = true, desc = "Send visual selection to omp with a prompt" })

	vim.api.nvim_create_user_command("PiSendBuffer", function()
		send_buffer()
	end, { desc = "Send entire buffer to omp with a prompt" })

	vim.api.nvim_create_user_command("PiSessions", function()
		list_sessions()
	end, { desc = "List running omp sessions" })

	vim.api.nvim_create_user_command("PiPing", function()
		ping_omp()
	end, { desc = "Check if omp is running" })
end

return {
	"pyman666/agent-buffer.nvim",
	event = "VeryLazy",
	keys = {
		{
			"<leader>.",
			toggle_omp,
			desc = "Toggle Oh My Pi",
			mode = { "n", "v", "t" },
		},
		{
			"<C-S-o>",
			focus_omp,
			desc = "Jump to OMP Terminal",
			mode = { "n", "v" },
		},
		{
			"<C-S-o>",
			jump_to_editor,
			desc = "Jump to Editor Buffer",
			mode = "t",
		},
		{
			"<leader>aa",
			function()
				open_dialog(leave_visual_and_capture())
			end,
			mode = { "n", "v" },
			desc = "Pi: Open dialog",
		},
		{
			"<leader>af",
			send_file,
			mode = "n",
			desc = "Pi: Send file",
		},
		{
			"<leader>as",
			send_selection_from_mapping,
			mode = "v",
			desc = "Pi: Send selection",
		},
		{
			"<leader>ab",
			send_buffer,
			mode = "n",
			desc = "Pi: Send buffer",
		},
		{
			"<leader>ao",
			list_sessions,
			mode = "n",
			desc = "Pi: List sessions",
		},
	},
	config = function()
		require("agent-buffer").setup({
			default_profile = OMP_PROFILE,
			profiles = {
				[OMP_PROFILE] = {
					cmd = omp_cmd(),
					dialog_hint = "escape/ctrl+c to cancel",
					dialog_pattern = "\n[ \t]*\n>[^\n]*\n[ \t]*\n",
				},
			},
			auto_insert = false,
			map_esc = false,
			close_on_exit = true,
			notify_on_exit = "always",
		})

		setup_commands()

		-- The terminal window must never be a tab's only window; see
		-- `restore_omp_layout`. `WinClosed` still resolves the closing window, so
		-- read what it showed here, before it is gone for good.
		local omp_layout = vim.api.nvim_create_augroup("omp_layout", { clear = true })
		vim.api.nvim_create_autocmd("WinClosed", {
			group = omp_layout,
			callback = function(args)
				restore_omp_layout(window_buffers(tonumber(args.match)))
			end,
		})
		-- The omp terminal is a sidebar, not an editor buffer: keep it unlisted
		-- so bufferline, :ls and :bnext do not show or cycle through it.
		vim.api.nvim_create_autocmd("User", {
			group = omp_layout,
			pattern = "AgentBufferOpen",
			callback = function(args)
				local data = args.data or {}
				if data.profile == OMP_PROFILE and data.bufnr and vim.api.nvim_buf_is_valid(data.bufnr) then
					-- `buflisted = false` fires BufDelete, which agent-buffer treats as
					-- buffer removal and drops the session from its state. Suppress
					-- autocommands while unlisting so the omp buffer stays reusable.
					vim.api.nvim_buf_call(data.bufnr, function()
						vim.cmd("noautocmd setlocal nobuflisted")
					end)
					vim.cmd("redrawtabline")
				end
			end,
		})
	end,
}
