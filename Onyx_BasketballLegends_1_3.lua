--[[
	Onyx Beta 1.3 - Basketball Legends
	Black + violet theme built from the Onyx logo (crown, chain ring, sparkles, purple storm clouds).
	New in 1.3: opaque high-contrast UI (no fog), snow when the menu opens, config system
	(create / load / overwrite / delete / autoload), re-run hook for server switches.

	Based on the config script by @primary (perfect shot bar + steal hitbox).
	GUI paths below were taken from that original script and are NOT verified
	by me against the live game: see the PATHS table to fix them if the game changed.

	Options at the top:
	  LOGO_IMAGE    = "rbxassetid://<id>"  your uploaded logo (used by the floating button and intro)
	  RELOAD_SOURCE = Lua code that re-runs this script after a server switch, for example
	                  'loadstring(game:HttpGet("https://your.host/onyx.lua"))()'
	                  or  'loadstring(readfile("onyx.lua"))()'
	                  Empty = not queued (then use your executor's autoexec folder instead).
	Configs are stored in <executor workspace>/OnyxBL/configs/<name>.json
]]

--// Services
local Players = game:GetService("Players")
local UserInputService = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local HttpService = game:GetService("HttpService")
local GuiService = game:GetService("GuiService")

local player = Players.LocalPlayer

--// If an older copy of this script is still running (server switch with autoexec, re-execute), unload it first
local genv = (type(getgenv) == "function" and getgenv()) or _G
if type(genv.__OnyxUnload) == "function" then
	pcall(genv.__OnyxUnload)
end

--// User options
local SHOW_INTRO = true          -- false skips the loading animation
local LOGO_IMAGE = ""            -- e.g. "rbxassetid://1234567890"
local RELOAD_SOURCE = ""         -- see header
local DISCORD_INVITE = "https://discord.gg/N9urHbuhHb"

--// Settings (live values, edited through the UI)
local Settings = {
	PerfectShot     = false,
	RequireBall     = true,    -- only fire when a "Basketball" is inside the character
	HoldBarFull     = false,   -- fallback: keep the bar full every frame while holding the ball
	TweenTime       = 0.001,   -- seconds the bar takes to fill
	StealHitbox     = false,
	ReachSize       = 5,       -- studs, applied to all three axes
	ArmTransparency = 0.9,     -- 0 = visible, 1 = invisible
	ArmColor        = Color3.fromRGB(255, 224, 189),
	Glide           = false,
	GlideSpeed      = 20,      -- extra studs/second while moving
	MobileTap       = true,    -- tapping the on-screen Shoot button triggers the perfect shot
	PinTime         = 0.6,     -- seconds the bar is forced full after each shot trigger
	SpoofReads      = true,    -- executor-only: game scripts reading the bar see it full
	AutoGuard       = false,   -- master switch for the guard assist
	AutoHoldKey     = true,    -- script holds the guard key itself whenever an opponent is in range
	FaceTarget      = true,    -- turn toward the nearest opponent while guarding
	FollowTarget    = false,   -- push toward the nearest opponent while guarding (off by default)
	GuardTurnRate   = 12,      -- how fast you turn toward the target (higher = snappier)
	GuardRange      = 25,      -- studs
	FollowSpeed     = 16,      -- studs/second
	FollowDistance  = 4,       -- studs to keep from the opponent
	IgnoreTeammates = true,
	GuardTouchY     = 0,       -- phone only: vertical correction (px) for the simulated guard-button touch
	Snow            = true,    -- snow effect while the menu is open
	Sounds          = true,    -- UI sound effects (clicks, toggles, slider ticks, menu open/close)
	SoundVolume     = 0.5,     -- 0..1, scales every UI sound
	Embers          = true,    -- drifting violet embers behind the menu
	SpoofClone      = true,    -- Spoof tab: full body clone (head, limbs, size) instead of clothes only
	SpoofAvatar     = true,    -- Spoof tab: copy the target user's avatar (local only)
	SpoofName       = true,    -- Spoof tab: show the target's name / your custom name (local only)
	SpoofReapply    = true,    -- Spoof tab: apply again after every respawn
}

--// Game GUI paths (relative to PlayerGui), copied from the original script
local PATHS = {
	ShootBar    = { "Visual", "Shooting", "Bar" },
	MobileShoot = { "Main", "Mobile", "Holder", "Shoot" },
}

local ARM_NAMES = {
	"RightHand", "LeftHand",
	"RightLowerArm", "LeftLowerArm",
	"RightUpperArm", "LeftUpperArm",
}

local connections = {}
local originals = {}   -- [BasePart] = saved properties, so disabling restores them
local unloaded = false
local OnyxUI

local function track(conn)
	table.insert(connections, conn)
	return conn
end

local function resolve(path)
	local node = player:FindFirstChild("PlayerGui")
	for _, name in ipairs(path) do
		if not node then return nil end
		node = node:FindFirstChild(name)
	end
	return node
end

--// Perfect Shot
local cachedBar
local pinUntil = 0
local hooked = setmetatable({}, { __mode = "k" })
local spoofInstalled = false
local guardTouchInputs = setmetatable({}, { __mode = "k" })  -- active touch/mouse inputs on the guard button
local hookedGuard = setmetatable({}, { __mode = "k" })

-- Phone/tablet without a keyboard. There, fake KEYBOARD input makes Roblox switch to PC mode:
-- the touch buttons and thumbstick disappear. So on these devices the guard is held by a simulated touch instead.
local function isTouchDevice()
	return UserInputService.TouchEnabled and not UserInputService.KeyboardEnabled
end

local function findGuardButton()
	for obj in pairs(hookedGuard) do
		if obj.Parent and obj:IsDescendantOf(game) and obj.Visible and obj.AbsoluteSize.X > 0 then
			return obj
		end
	end
	return nil
end

-- Screen point of the middle of a button, plus the top-bar inset when its ScreenGui does not ignore it.
local function guardTouchPoint(btn)
	local p = btn.AbsolutePosition + btn.AbsoluteSize / 2
	local gui = btn:FindFirstAncestorOfClass("ScreenGui")
	if gui and not gui.IgnoreGuiInset then p = p + GuiService:GetGuiInset() end
	return p + Vector2.new(0, Settings.GuardTouchY)
end

-- Tries the known path first, then searches PlayerGui for "Bar" inside a "Shooting" container.
local function findShootBar()
	if cachedBar and cachedBar:IsDescendantOf(game) then return cachedBar end
	cachedBar = resolve(PATHS.ShootBar)
	if cachedBar then return cachedBar end
	local pg = player:FindFirstChild("PlayerGui")
	if pg then
		for _, d in ipairs(pg:GetDescendants()) do
			if d.Name == "Bar" and d:IsA("GuiObject") and d.Parent and d.Parent.Name == "Shooting" then
				cachedBar = d
				return d
			end
		end
	end
	return nil
end

local function hasBall()
	local char = player.Character
	return char ~= nil and char:FindFirstChild("Basketball") ~= nil
end

-- Executor-only: makes the game's own scripts read the bar as full, so the shot is perfect
-- no matter when the game samples it. Needs hookmetamethod and checkcaller.
local function installSpoof()
	if spoofInstalled then return true end
	if type(hookmetamethod) ~= "function" or type(checkcaller) ~= "function" then return false end
	local ok = pcall(function()
		local old
		local function handler(self, key)
			if Settings.PerfectShot and Settings.SpoofReads and not unloaded
				and cachedBar ~= nil and self == cachedBar and not checkcaller() then
				if key == "Size" then
					return UDim2.fromScale(1, 1)
				elseif key == "AbsoluteSize" then
					local par = old(self, "Parent")
					if par then return old(par, "AbsoluteSize") end
				end
			end
			return old(self, key)
		end
		old = hookmetamethod(game, "__index", type(newcclosure) == "function" and newcclosure(handler) or handler)
	end)
	spoofInstalled = ok
	return ok
end

local function shoot()
	if unloaded or not Settings.PerfectShot then return end
	if Settings.RequireBall and not hasBall() then return end
	local bar = findShootBar()
	if not bar then return end
	bar:TweenSize(UDim2.fromScale(1, 1), Enum.EasingDirection.Out,
		Enum.EasingStyle.Linear, Settings.TweenTime, true)
	bar.Size = UDim2.fromScale(1, 1)
	pinUntil = os.clock() + Settings.PinTime
end

-- Prints what the script can and cannot see, to the developer console (F9).
local function diagnose()
	local bar = findShootBar()
	local char = player.Character
	print("[BL] ---- diagnostics ----")
	print("[BL] shoot bar:", bar and bar:GetFullName() or "NOT FOUND")
	if bar then
		local names = {}
		for _, c in ipairs(bar.Parent:GetChildren()) do
			table.insert(names, c.Name .. " (" .. c.ClassName .. ")")
		end
		print("[BL] siblings of bar:", table.concat(names, ", "))
		print("[BL] bar size now:", tostring(bar.Size))
	end
	local hookedCount = 0
	for obj in pairs(hooked) do
		hookedCount += 1
		print("[BL] hooked shoot control:", obj:GetFullName(), "(" .. obj.ClassName .. ")")
	end
	print("[BL] hooked shoot controls:", hookedCount)
	print("[BL] mobile shoot button (original path):", resolve(PATHS.MobileShoot) and "found" or "NOT FOUND")
	print("[BL] hookmetamethod/checkcaller available:", type(hookmetamethod) == "function" and type(checkcaller) == "function")
	print("[BL] bar read spoof installed:", spoofInstalled)
	local guardCount = 0
	for obj in pairs(hookedGuard) do
		guardCount += 1
		print("[BL] hooked guard control:", obj:GetFullName(), "(" .. obj.ClassName .. ")")
	end
	print("[BL] hooked guard controls:", guardCount)
	print("[BL] touch-only device (guard uses simulated touch):", isTouchDevice())
	local gb = findGuardButton()
	print("[BL] guard button for touch hold:", gb and gb:GetFullName() or "NOT FOUND",
		gb and tostring(guardTouchPoint(gb)) or "")
	local pg = player:FindFirstChild("PlayerGui")
	if pg then
		for _, d in ipairs(pg:GetDescendants()) do
			if d.Name == "Mobile" then
				local names = {}
				for _, c in ipairs(d:GetDescendants()) do
					if c:IsA("GuiObject") then table.insert(names, c.Name .. " (" .. c.ClassName .. ")") end
				end
				print("[BL] controls under", d:GetFullName() .. ":", table.concat(names, ", "))
				break
			end
		end
	end
	print("[BL] character:", char and char:GetFullName() or "none")
	if char then
		local names = {}
		for _, c in ipairs(char:GetChildren()) do table.insert(names, c.Name) end
		print("[BL] character children:", table.concat(names, ", "))
	end
	print("[BL] 'Basketball' in character:", hasBall())
end

local function onTap()
	if Settings.MobileTap then shoot() end
end

-- The Shoot control sits under a "Mobile" container; match it by name so a moved path still works.
local function isMobileShoot(obj)
	if obj.Name ~= "Shoot" or not obj:IsA("GuiObject") then return false end
	local p = obj.Parent
	while p and p ~= game do
		if p.Name == "Mobile" then return true end
		p = p.Parent
	end
	return false
end

local function hookShootObject(obj)
	if hooked[obj] then return end
	hooked[obj] = true
	-- InputBegan works for buttons and plain frames alike, on touch and mouse.
	track(obj.InputBegan:Connect(function(input)
		local t = input.UserInputType
		if t == Enum.UserInputType.Touch or t == Enum.UserInputType.MouseButton1 then
			onTap()
		end
	end))
	if obj:IsA("GuiButton") then
		track(obj.Activated:Connect(onTap))
	end
end

local function isMobileGuard(obj)
	if not obj:IsA("GuiObject") then return false end
	local n = obj.Name:lower()
	if not (n:find("guard") or n:find("defen")) then return false end
	local p = obj.Parent
	while p and p ~= game do
		if p.Name == "Mobile" then return true end
		p = p.Parent
	end
	return false
end

-- Holding the on-screen guard button counts as "guard held" for the assist.
local function hookGuardObject(obj)
	if hookedGuard[obj] then return end
	hookedGuard[obj] = true
	track(obj.InputBegan:Connect(function(input)
		local t = input.UserInputType
		if t == Enum.UserInputType.Touch or t == Enum.UserInputType.MouseButton1 then
			guardTouchInputs[input] = true
		end
	end))
end

local function hookMobileButtons()
	local pg = player:WaitForChild("PlayerGui")
	for _, d in ipairs(pg:GetDescendants()) do
		if isMobileShoot(d) then hookShootObject(d)
		elseif isMobileGuard(d) then hookGuardObject(d) end
	end
	-- the game may rebuild its GUI (respawn, new match): hook new copies as they appear
	track(pg.DescendantAdded:Connect(function(d)
		task.defer(function()
			if not d.Parent then return end
			if isMobileShoot(d) then hookShootObject(d)
			elseif isMobileGuard(d) then hookGuardObject(d) end
		end)
	end))
end

--// Steal Hitbox
local function applyArm(arm)
	if not originals[arm] then
		originals[arm] = {
			Size = arm.Size, Transparency = arm.Transparency, Material = arm.Material,
			Color = arm.Color, Massless = arm.Massless, CanCollide = arm.CanCollide,
		}
	end
	arm.Size = Vector3.new(Settings.ReachSize, Settings.ReachSize, Settings.ReachSize)
	arm.Transparency = Settings.ArmTransparency
	arm.Material = Enum.Material.SmoothPlastic
	arm.Color = Settings.ArmColor
	arm.Massless = true
	arm.CanCollide = false
end

local function applyHitbox(character)
	if not (character and Settings.StealHitbox) then return end
	for _, name in ipairs(ARM_NAMES) do
		local arm = character:FindFirstChild(name)
		if arm and arm:IsA("BasePart") then
			applyArm(arm)
		end
	end
end

local function restoreHitbox()
	for arm, saved in pairs(originals) do
		if arm.Parent then
			for prop, value in pairs(saved) do
				arm[prop] = value
			end
		end
	end
	table.clear(originals)
end

local function setupCharacter(character)
	task.wait(1)
	applyHitbox(character)
	track(character.DescendantAdded:Connect(function(desc)
		if table.find(ARM_NAMES, desc.Name) then
			applyHitbox(character)
		end
	end))
end

--// Movement
local function glideStep(dt)
	if not Settings.Glide then return end
	local char = player.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	local root = char and char:FindFirstChild("HumanoidRootPart")
	if not (hum and root) or hum.Health <= 0 or hum.Sit then return end
	local dir = hum.MoveDirection
	if dir.Magnitude < 0.1 then return end
	root.CFrame = root.CFrame + dir.Unit * Settings.GlideSpeed * dt
end

--// Overlay helpers (own GUI so the name and Discord link work even if OnyxUI hides them on mobile)
local function notify(title, content, duration)
	if OnyxUI then
		pcall(function()
			OnyxUI:Notify({ Title = title, Content = content, Duration = duration or 5 })
		end)
	end
end

local function new(class, props, parent)
	local o = Instance.new(class)
	for k, v in pairs(props) do o[k] = v end
	o.Parent = parent
	return o
end

local function makeGui(name)
	local g = new("ScreenGui", {
		Name = name, ResetOnSpawn = false, IgnoreGuiInset = true,
		DisplayOrder = 999, ZIndexBehavior = Enum.ZIndexBehavior.Sibling,
	})
	local ok = pcall(function()
		if type(gethui) ~= "function" then error("no gethui") end
		g.Parent = gethui()
	end)
	if not ok or not g.Parent then
		g.Parent = player:WaitForChild("PlayerGui")
	end
	return g
end

--// Theme: black + violet neon, taken from the Onyx logo (silver lettering, purple storm light)
local Theme = {
	Bg1        = Color3.fromRGB(66, 38, 128),
	Bg2        = Color3.fromRGB(34, 18, 74),
	Sidebar    = Color3.fromRGB(44, 24, 92),
	Element    = Color3.fromRGB(86, 56, 156),
	ElementHi  = Color3.fromRGB(110, 76, 190),
	Accent     = Color3.fromRGB(150, 66, 255),
	AccentDark = Color3.fromRGB(96, 32, 206),
	AccentSoft = Color3.fromRGB(198, 154, 255),
	Off        = Color3.fromRGB(104, 84, 156),
	Stroke     = Color3.fromRGB(168, 120, 255),
	Text       = Color3.fromRGB(244, 240, 252),
	SubText    = Color3.fromRGB(226, 212, 252),
	Silver     = Color3.fromRGB(190, 184, 206),
}
local TI_FAST = TweenInfo.new(0.15, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
local TI_MED = TweenInfo.new(0.28, Enum.EasingStyle.Quint, Enum.EasingDirection.Out)
local TI_POP = TweenInfo.new(0.42, Enum.EasingStyle.Back, Enum.EasingDirection.Out)
local WHITE = Color3.new(1, 1, 1)

local function tween(obj, info, props)
	local t = TweenService:Create(obj, info, props)
	t:Play()
	return t
end

local function corner(parent, radius)
	return new("UICorner", { CornerRadius = UDim.new(0, radius) }, parent)
end

local function circle(parent)
	return new("UICorner", { CornerRadius = UDim.new(1, 0) }, parent)
end

local function outline(parent, color, thickness, transparency)
	return new("UIStroke", {
		Color = color, Thickness = thickness or 1, Transparency = transparency or 0,
		ApplyStrokeMode = Enum.ApplyStrokeMode.Border,
	}, parent)
end

local function gradient(parent, c0, c1, rotation)
	return new("UIGradient", { Color = ColorSequence.new(c0, c1), Rotation = rotation or 0 }, parent)
end

-- Soft glow made of stacked translucent rounded shapes inside a CanvasGroup, so the whole
-- glow fades with a single GroupTransparency tween. Starts fully transparent.
local function softGlow(parent, color, w, h, radius, layers, strength, inset)
	local group = new("CanvasGroup", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(w, h), BackgroundTransparency = 1, GroupTransparency = 1,
	}, parent)
	local alpha = strength / layers
	for i = 1, layers do
		local ins = inset * (i - 1) / math.max(layers - 1, 1)
		local layer = new("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
			Size = UDim2.fromOffset(w - ins * 2, h - ins * 2), BackgroundColor3 = color,
			BackgroundTransparency = 1 - alpha, BorderSizePixel = 0,
		}, group)
		corner(layer, math.max(radius - ins, 0))
	end
	return group
end

-- Neon wireframe crown (five spikes on a band) drawn from thin rotated bars; `w` is its pixel width.
local function buildCrown(parent, w, position)
	local h = w * 0.62
	local crown = new("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = position,
		Size = UDim2.fromOffset(w, h), BackgroundTransparency = 1,
	}, parent)
	local thick = math.max(1.5, w * 0.022)
	local baseY = h - w * 0.12
	local band = new("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(w / 2, h - w * 0.06),
		Size = UDim2.fromOffset(w * 0.92, w * 0.1), BackgroundColor3 = WHITE, BorderSizePixel = 0,
	}, crown)
	corner(band, math.max(2, w * 0.03))
	gradient(band, Theme.AccentSoft, Theme.AccentDark, 0)
	local heights = { 0.26, 0.34, 0.46, 0.34, 0.26 }
	local halfBase = w * 0.09
	for i = 1, 5 do
		local cx = w * (0.14 + (i - 1) * 0.18)
		local rise = w * heights[i]
		local len = math.sqrt(halfBase * halfBase + rise * rise)
		local ang = math.deg(math.atan(rise / halfBase))
		for side = -1, 1, 2 do
			local bar = new("Frame", {
				AnchorPoint = Vector2.new(0.5, 0.5),
				Position = UDim2.fromOffset(cx + side * halfBase / 2, baseY - rise / 2),
				Size = UDim2.fromOffset(len, thick), Rotation = side * ang,
				BackgroundColor3 = WHITE, BorderSizePixel = 0,
			}, crown)
			corner(bar, thick / 2)
			gradient(bar, Theme.AccentSoft, Theme.Accent, side * 90)
		end
		local gem = new("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(cx, baseY - rise),
			Size = UDim2.fromOffset(thick * 2.6, thick * 2.6), BackgroundColor3 = WHITE, BorderSizePixel = 0,
		}, crown)
		circle(gem)
	end
	return crown
end

-- Four-point sparkle (two thin crossed bars); returns the container.
local function buildSparkle(parent, size, position)
	local s = new("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = position,
		Size = UDim2.fromOffset(size, size), BackgroundTransparency = 1,
	}, parent)
	for _, dims in ipairs({ { size, 2 }, { 2, size } }) do
		local bar = new("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
			Size = UDim2.fromOffset(dims[1], dims[2]), BackgroundColor3 = Theme.AccentSoft, BorderSizePixel = 0,
		}, s)
		circle(bar)
	end
	local core = new("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(5, 5), BackgroundColor3 = WHITE, BorderSizePixel = 0,
	}, s)
	circle(core)
	return s
end

-- Snow layer: `count` flakes falling inside a container frame. SetOn(true) makes it pour in from the top,
-- SetOn(false) fades it out. Step() is cheap when the layer is off. Positions are in scale, so the
-- layer works at any size.
local function makeSnow(parent, count, sizeMin, sizeMax, clip)
	local group = new("Frame", {
		Name = "Snow", Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1,
		ClipsDescendants = clip and true or false, Visible = false,
	}, parent)
	local snow = { group = group, alpha = 0, target = 0, flakes = {} }
	for i = 1, count do
		local size = math.random(sizeMin, sizeMax)
		local base = 0.05 + math.random() * 0.4
		local f = new("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5), Size = UDim2.fromOffset(size, size),
			BackgroundColor3 = (i % 3 == 0) and Theme.AccentSoft or WHITE,
			BackgroundTransparency = 1, BorderSizePixel = 0,
		}, group)
		circle(f)
		snow.flakes[i] = {
			frame = f, base = base, x = math.random(), y = math.random(),
			speed = 0.05 + size * 0.022 + math.random() * 0.03,
			sway = 0.004 + math.random() * 0.012, phase = math.random() * 6.28, rate = 0.6 + math.random() * 1.2,
		}
	end
	function snow:SetOn(on)
		if on and self.target == 0 then
			for _, fl in ipairs(self.flakes) do fl.y = -math.random() * 1.1 end
		end
		self.target = on and 1 or 0
	end
	function snow:Step(dt, t)
		if self.target == 0 and self.alpha <= 0.004 then
			if self.group.Visible then self.group.Visible = false end
			return
		end
		if not self.group.Visible then self.group.Visible = true end
		self.alpha += (self.target - self.alpha) * math.min(1, dt * 3.5)
		for _, fl in ipairs(self.flakes) do
			fl.y += fl.speed * dt
			if fl.y > 1.05 then
				fl.y = -0.05
				fl.x = math.random()
			end
			fl.frame.BackgroundTransparency = 1 - (1 - fl.base) * self.alpha
			fl.frame.Position = UDim2.fromScale(fl.x + math.sin(t * fl.rate + fl.phase) * fl.sway, fl.y)
		end
	end
	return snow
end

--// UI sounds: Roblox's built-in client sounds, each reused at different pitches. These rbxasset paths are
-- NOT verified on your client. If one is silent, swap its id for an rbxassetid://<id> you trust, or "" to mute it.
-- Settings.Sounds and Settings.SoundVolume (Settings tab) control all of them.
local SFX = {
	click   = { id = "rbxasset://sounds/button.wav",              volume = 0.55, speed = 1.0 },
	hover   = { id = "rbxasset://sounds/clickfast.wav",           volume = 0.15, speed = 1.7 },
	on      = { id = "rbxasset://sounds/switch.wav",              volume = 0.6,  speed = 1.25 },
	off     = { id = "rbxasset://sounds/switch.wav",              volume = 0.5,  speed = 0.8 },
	tick    = { id = "rbxasset://sounds/clickfast.wav",           volume = 0.3,  speed = 1.0 },
	tab     = { id = "rbxasset://sounds/snap.wav",                volume = 0.45, speed = 1.1 },
	open    = { id = "rbxasset://sounds/swoosh.wav",              volume = 0.5,  speed = 1.15 },
	close   = { id = "rbxasset://sounds/swoosh.wav",              volume = 0.45, speed = 0.8 },
	notify  = { id = "rbxasset://sounds/electronicpingshort.wav", volume = 0.5,  speed = 1.0 },
	success = { id = "rbxasset://sounds/electronicpingshort.wav", volume = 0.55, speed = 1.35 },
	error   = { id = "rbxasset://sounds/bass.wav",                volume = 0.5,  speed = 1.0 },
}
local sfxFolder
local sfxSounds = {}
local sfxLast = {}

local function playSfx(name, speedMul, volMul)
	if unloaded or not Settings.Sounds then return end
	local spec = SFX[name]
	if not spec or spec.id == "" then return end
	local now = os.clock()
	if sfxLast[name] and now - sfxLast[name] < 0.03 then return end
	sfxLast[name] = now
	pcall(function()
		if not sfxFolder or not sfxFolder.Parent then
			sfxFolder = new("Folder", { Name = "OnyxSfx" }, game:GetService("SoundService"))
			table.clear(sfxSounds)
		end
		local snd = sfxSounds[name]
		if not snd or not snd.Parent then
			snd = new("Sound", { Name = name, SoundId = spec.id }, sfxFolder)
			sfxSounds[name] = snd
		end
		snd.PlaybackSpeed = spec.speed * (speedMul or 1)
		snd.Volume = math.clamp(spec.volume * (volMul or 1) * Settings.SoundVolume, 0, 10)
		snd:Play()
	end)
end

-- Violet embers drifting upward and flickering. Step(dt, t, on) moves them; hidden and free when off.
local function makeEmbers(parent, count)
	local group = new("Frame", {
		Name = "Embers", Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, ClipsDescendants = true,
	}, parent)
	local list = {}
	for i = 1, count do
		local size = math.random(2, 4)
		local f = new("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5), Size = UDim2.fromOffset(size, size), BorderSizePixel = 0,
			BackgroundColor3 = (i % 2 == 0) and Theme.AccentSoft or Theme.Accent, BackgroundTransparency = 1,
		}, group)
		circle(f)
		list[i] = {
			frame = f, x = math.random(), y = math.random(), speed = 0.04 + math.random() * 0.08,
			sway = 0.01 + math.random() * 0.02, phase = math.random() * 6.28, rate = 0.8 + math.random() * 1.5,
		}
	end
	local embers = { group = group }
	function embers:Step(dt, t, on)
		if group.Visible ~= on then group.Visible = on end
		if not on then return end
		for _, e in ipairs(list) do
			e.y = e.y - e.speed * dt
			if e.y < -0.05 then
				e.y = 1.05
				e.x = math.random()
			end
			local vis = (0.45 + 0.35 * math.sin(t * 3 + e.phase)) * math.clamp(e.y * 3, 0, 1)
			e.frame.BackgroundTransparency = 1 - vis
			e.frame.Position = UDim2.fromScale(e.x + math.sin(t * e.rate + e.phase) * e.sway, e.y)
		end
	end
	return embers
end

local overlay, linkGui

-- Floating round button that opens/closes the menu (works with a finger, no keyboard needed).
local function buildOverlay()
	overlay = makeGui("OnyxOverlay")
	local holder = new("Frame", {
		Name = "ToggleMenu", AnchorPoint = Vector2.new(0, 0.5), Position = UDim2.new(0, 10, 0.5, 0),
		Size = UDim2.fromOffset(56, 56), BackgroundTransparency = 1,
	}, overlay)
	local pulse = new("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(50, 50), BackgroundTransparency = 1,
	}, holder)
	circle(pulse)
	local pulseStroke = outline(pulse, Theme.Accent, 2, 0.4)
	local toggle = new("TextButton", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(50, 50), BackgroundColor3 = WHITE, AutoButtonColor = false,
		Text = "",
	}, holder)
	circle(toggle)
	new("UIGradient", {
		Color = ColorSequence.new(Color3.fromRGB(44, 20, 88), Color3.fromRGB(4, 2, 10)), Rotation = 45,
	}, toggle)
	local rim = outline(toggle, WHITE, 2.5, 0)
	local rimGrad = new("UIGradient", {
		Color = ColorSequence.new({
			ColorSequenceKeypoint.new(0, Theme.AccentSoft), ColorSequenceKeypoint.new(0.5, Theme.AccentDark),
			ColorSequenceKeypoint.new(1, Theme.AccentSoft),
		}),
	}, rim)
	if LOGO_IMAGE ~= "" then
		local img = new("ImageLabel", {
			Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, Image = LOGO_IMAGE,
			ScaleType = Enum.ScaleType.Crop, ZIndex = 2,
		}, toggle)
		circle(img)
	else
		new("TextLabel", {
			Size = UDim2.fromScale(1, 1), Position = UDim2.fromOffset(0, 3), BackgroundTransparency = 1, Text = "O",
			Font = Enum.Font.GothamBlack, TextSize = 24, TextColor3 = Theme.Silver, ZIndex = 2,
		}, toggle)
		local crownMini = buildCrown(toggle, 18, UDim2.new(0.5, 0, 0, 9))
		crownMini.ZIndex = 2
	end
	local pop = new("UIScale", { Scale = 1 }, holder)
	toggle.MouseEnter:Connect(function() tween(pop, TI_FAST, { Scale = 1.1 }) end)
	toggle.MouseLeave:Connect(function() tween(pop, TI_FAST, { Scale = 1 }) end)
	toggle.Activated:Connect(function()
		if OnyxUI then OnyxUI:SetVisibility(not OnyxUI.Visible) end
	end)
	track(RunService.Heartbeat:Connect(function()
		local t = os.clock()
		local p = (t % 2.4) / 2.4
		pulse.Size = UDim2.fromOffset(50 + 30 * p, 50 + 30 * p)
		pulseStroke.Transparency = 0.35 + 0.65 * p
		rimGrad.Rotation = (t * 110) % 360
	end))
end

local function showLinkBox()
	if linkGui then linkGui:Destroy() end
	linkGui = makeGui("OnyxLink")
	local frame = new("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(340, 160), BackgroundColor3 = Theme.Bg2,
	}, linkGui)
	corner(frame, 14)
	outline(frame, Theme.Accent, 1.5, 0.1)
	gradient(frame, Theme.Bg1, Theme.Bg2, 115)
	new("TextLabel", {
		Position = UDim2.new(0, 14, 0, 10), Size = UDim2.new(1, -28, 0, 40), BackgroundTransparency = 1,
		Text = "Tap the box, select all, copy, then paste the link into your browser.",
		TextWrapped = true, Font = Enum.Font.Gotham, TextSize = 13, TextColor3 = Theme.Text,
	}, frame)
	local box = new("TextBox", {
		Position = UDim2.new(0, 14, 0, 58), Size = UDim2.new(1, -28, 0, 34), Text = DISCORD_INVITE,
		ClearTextOnFocus = false, Font = Enum.Font.GothamMedium, TextSize = 14,
		TextColor3 = Theme.Text, BackgroundColor3 = Theme.Element,
	}, frame)
	corner(box, 8)
	outline(box, Theme.Stroke, 1, 0.4)
	local close = new("TextButton", {
		Position = UDim2.new(0, 14, 1, -48), Size = UDim2.new(1, -28, 0, 34), Text = "Close",
		Font = Enum.Font.GothamBold, TextSize = 14, TextColor3 = Theme.Text, AutoButtonColor = false,
		BackgroundColor3 = Theme.AccentDark,
	}, frame)
	corner(close, 8)
	close.MouseEnter:Connect(function() tween(close, TI_FAST, { BackgroundColor3 = Theme.Accent }) end)
	close.MouseLeave:Connect(function() tween(close, TI_FAST, { BackgroundColor3 = Theme.AccentDark }) end)
	close.Activated:Connect(function()
		if linkGui then linkGui:Destroy() linkGui = nil end
	end)
end

local function copyText(text)
	local f = (type(setclipboard) == "function" and setclipboard)
		or (type(toclipboard) == "function" and toclipboard)
		or (type(set_clipboard) == "function" and set_clipboard)
	if not f and type(Clipboard) == "table" and type(Clipboard.set) == "function" then
		f = Clipboard.set
	end
	if not f then return false end
	return (pcall(f, text))
end

--// Defense (auto guard)
local guardKeyHeld = false
local autoHeld = false
local holdUnavailable = false
local vim

local function getGuardKey()
	local flag = OnyxUI and OnyxUI.Flags and OnyxUI.Flags.GuardKey
	local name = flag and flag.CurrentKeybind or "G"
	local ok, key = pcall(function() return Enum.KeyCode[name] end)
	return ok and key or Enum.KeyCode.G
end

local TOUCH_ID = 7341
local guardTouchPos
local noGuardButtonNotified = false

-- Phone: presses/releases the on-screen guard button with a simulated touch (touch id 7341, separate from
-- the thumbstick finger). State numbers are Enum.UserInputState: 0 = Begin, 2 = End.
local function sendGuardTouch(down)
	if vim == nil then
		local ok, svc = pcall(function() return game:GetService("VirtualInputManager") end)
		vim = ok and svc or false
	end
	if not vim then return false end
	if down then
		local btn = findGuardButton()
		if not btn then return false end
		local p = guardTouchPoint(btn)
		local ok = pcall(function() vim:SendTouchEvent(TOUCH_ID, 0, p.X, p.Y) end)
		if ok then guardTouchPos = p end
		return ok
	end
	local p = guardTouchPos
	if not p then return true end
	local ok = pcall(function() vim:SendTouchEvent(TOUCH_ID, 2, p.X, p.Y) end)
	if ok then guardTouchPos = nil end
	return ok
end

-- Presses or releases the guard. Never sends keyboard input on a phone.
local function sendKey(down)
	if isTouchDevice() then return sendGuardTouch(down) end
	if vim == nil then
		local ok, svc = pcall(function() return game:GetService("VirtualInputManager") end)
		vim = ok and svc or false
	end
	local key = getGuardKey()
	if vim then
		local ok = pcall(function() vim:SendKeyEvent(down, key, false, game) end)
		if ok then return true end
	end
	local f = down and keypress or keyrelease
	local v = key.Value
	if type(f) == "function" and v >= 97 and v <= 122 then
		return (pcall(f, v - 32)) -- letter keys: Windows virtual-key = uppercase ASCII
	end
	return false
end

local lastHoldChange = 0
local guardTargetPlayer
local rotatedHum, savedAutoRotate

-- Presses/releases the guard. Changes are debounced (0.25s) so it can't flicker when an opponent
-- hovers at the edge of the range; force skips the debounce for cleanup.
local function setAutoHold(down, force)
	if down == autoHeld or (down and holdUnavailable) then return end
	if not force and os.clock() - lastHoldChange < 0.25 then return end
	if sendKey(down) then
		autoHeld = down
		lastHoldChange = os.clock()
	elseif down then
		if isTouchDevice() and findGuardButton() == nil then
			-- the game GUI may still be loading or rebuilding: retry later, tell the player once
			lastHoldChange = os.clock()
			if not noGuardButtonNotified then
				noGuardButtonNotified = true
				notify("Guard button not found", "Hold the on-screen guard button yourself; the turn/follow assist still works. Run Diagnostics on the Shooting tab.", 8)
			end
		else
			holdUnavailable = true
			notify("Auto Hold unavailable", "No way to send the guard input on this executor. Hold the guard key/button yourself.", 7)
		end
	end
end

local function releaseRotate()
	if rotatedHum then
		if rotatedHum.Parent then rotatedHum.AutoRotate = savedAutoRotate end
		rotatedHum = nil
	end
end

-- Single cleanup path: release the key and give turning back to the humanoid.
local function releaseGuard()
	setAutoHold(false, true)
	releaseRotate()
	guardKeyHeld = false
	table.clear(guardTouchInputs)
	guardTargetPlayer = nil
end

local function opponentRoot(other)
	if other == player then return nil end
	if Settings.IgnoreTeammates and other.Team ~= nil and other.Team == player.Team then return nil end
	local oc = other.Character
	local oroot = oc and oc:FindFirstChild("HumanoidRootPart")
	local ohum = oc and oc:FindFirstChildOfClass("Humanoid")
	if oroot and ohum and ohum.Health > 0 then return oroot end
	return nil
end

local function distanceTo(root, oroot)
	local d = (oroot.Position - root.Position).Magnitude
	if d == d and d < math.huge then return d end
	return nil
end

-- Nearest opponent in range. The current target is kept until it leaves range + 6 studs or
-- someone is clearly closer (3+ studs), so two players at similar distance can't make you flip-flop.
local function pickTarget(root)
	local keepRoot, keepDist
	if guardTargetPlayer then
		local r = opponentRoot(guardTargetPlayer)
		local d = r and distanceTo(root, r)
		if d and d <= Settings.GuardRange + 6 then keepRoot, keepDist = r, d end
	end
	local best, bestDist, bestPlayer
	for _, other in ipairs(Players:GetPlayers()) do
		local r = opponentRoot(other)
		local d = r and distanceTo(root, r)
		if d and d <= Settings.GuardRange and (not bestDist or d < bestDist) then
			best, bestDist, bestPlayer = r, d, other
		end
	end
	if keepRoot and (not bestDist or keepDist <= bestDist + 3) then return keepRoot end
	guardTargetPlayer = bestPlayer
	return best
end

local function guardStep(dt)
	local char = player.Character
	local root = char and char:FindFirstChild("HumanoidRootPart")
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	local alive = root ~= nil and hum ~= nil and hum.Health > 0
	local target = nil
	if Settings.AutoGuard and alive then
		target = pickTarget(root)
	else
		guardTargetPlayer = nil
	end

	setAutoHold(Settings.AutoGuard and Settings.AutoHoldKey and target ~= nil)

	local active = target ~= nil and (guardKeyHeld or next(guardTouchInputs) ~= nil or autoHeld)
	if not active then
		releaseRotate()
		return
	end

	local flat = Vector3.new(target.Position.X - root.Position.X, 0, target.Position.Z - root.Position.Z)
	local dist = flat.Magnitude
	if dist < 0.05 then return end

	if Settings.FaceTarget then
		-- turn smoothly instead of snapping; AutoRotate is off meanwhile so the humanoid doesn't fight it
		if rotatedHum ~= hum then
			releaseRotate()
			rotatedHum = hum
			savedAutoRotate = hum.AutoRotate
		end
		hum.AutoRotate = false
		local goal = CFrame.lookAt(root.Position, root.Position + flat)
		root.CFrame = root.CFrame:Lerp(goal, 1 - math.exp(-Settings.GuardTurnRate * dt))
	else
		releaseRotate()
	end

	if Settings.FollowTarget and dist > Settings.FollowDistance + 0.75 then
		-- horizontal velocity only (keeps gravity/jumps), easing off as we arrive
		local want = math.min(Settings.FollowSpeed, (dist - Settings.FollowDistance) * 6)
		local v = root.AssemblyLinearVelocity
		local cur = Vector3.new(v.X, 0, v.Z)
		local blended = cur:Lerp(flat.Unit * want, 1 - math.exp(-10 * dt))
		root.AssemblyLinearVelocity = Vector3.new(blended.X, v.Y, blended.Z)
	end
end

--// Onyx UI library (own theme, animated; no external UI dependency)
local function fire(callback, ...)
	if type(callback) ~= "function" then return end
	local args = table.pack(...)
	task.spawn(function()
		local ok, err = pcall(callback, table.unpack(args, 1, args.n))
		if not ok then warn("[Onyx] callback error:", err) end
	end)
end

local function decimalsOf(step)
	local str = tostring(step)
	local dot = str:find("%.")
	return dot and (#str - dot) or 0
end

-- Pure: maps a 0..1 position on a bar to a value snapped to `step` inside [min, max].
local function snapValue(min, max, step, t)
	local raw = min + math.clamp(t, 0, 1) * (max - min)
	local snapped = min + math.floor((raw - min) / step + 0.5) * step
	snapped = math.clamp(snapped, min, max)
	return tonumber(string.format("%." .. decimalsOf(step) .. "f", snapped))
end

local function rowLabel(parent, text, rightPad)
	return new("TextLabel", {
		Position = UDim2.fromOffset(14, 0), Size = UDim2.new(1, -(rightPad + 14), 1, 0),
		BackgroundTransparency = 1, Text = text, Font = Enum.Font.GothamMedium, TextSize = 14,
		TextColor3 = Theme.Text, TextXAlignment = Enum.TextXAlignment.Left,
		TextTruncate = Enum.TextTruncate.AtEnd,
	}, parent)
end

-- Expanding circle that fades out where a button was pressed.
local function ripple(row, input)
	if not (input and input.Position) then return end
	local x = input.Position.X - row.AbsolutePosition.X
	local y = input.Position.Y - row.AbsolutePosition.Y
	if x < 0 or y < 0 or x > row.AbsoluteSize.X or y > row.AbsoluteSize.Y then return end
	local dot = new("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(x, y), Size = UDim2.fromOffset(0, 0),
		BackgroundColor3 = WHITE, BackgroundTransparency = 0.55, BorderSizePixel = 0, ZIndex = 5,
	}, row)
	circle(dot)
	local reach = row.AbsoluteSize.X * 2
	tween(dot, TweenInfo.new(0.55, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
		{ Size = UDim2.fromOffset(reach, reach), BackgroundTransparency = 1 })
	task.delay(0.6, function() dot:Destroy() end)
end

-- Expanding ring where something was switched (center is in the row's own pixel space).
local function pulseRing(row, center, color)
	local ring = new("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(center.X, center.Y),
		Size = UDim2.fromOffset(10, 10), BackgroundTransparency = 1, ZIndex = 5,
	}, row)
	circle(ring)
	local st = outline(ring, color, 2, 0.1)
	local info = TweenInfo.new(0.45, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
	tween(ring, info, { Size = UDim2.fromOffset(54, 54) })
	tween(st, info, { Transparency = 1 })
	task.delay(0.5, function() ring:Destroy() end)
end

-- Small burst of sparks flying out of a point.
local function sparkBurst(row, center, count)
	for i = 1, count do
		local a = (i / count) * math.pi * 2 + math.random() * 0.6
		local dist = 16 + math.random() * 16
		local dot = new("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(center.X, center.Y),
			Size = UDim2.fromOffset(4, 4), BorderSizePixel = 0, ZIndex = 5,
			BackgroundColor3 = (i % 2 == 0) and WHITE or Theme.AccentSoft,
		}, row)
		circle(dot)
		local info = TweenInfo.new(0.45 + math.random() * 0.2, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
		tween(dot, info, {
			Position = UDim2.fromOffset(center.X + math.cos(a) * dist, center.Y + math.sin(a) * dist),
			BackgroundTransparency = 1, Size = UDim2.fromOffset(1, 1),
		})
		task.delay(0.75, function() dot:Destroy() end)
	end
end

-- Slider track with a generous touch area; returns the hit frame and the fill frame.
local function makeBar(parent, position, widthOffset)
	local hit = new("Frame", {
		Position = position, Size = UDim2.new(1, widthOffset or -28, 0, 24), BackgroundTransparency = 1,
	}, parent)
	local rail = new("Frame", {
		AnchorPoint = Vector2.new(0, 0.5), Position = UDim2.fromScale(0, 0.5),
		Size = UDim2.new(1, 0, 0, 8), BackgroundColor3 = Theme.Bg2, BorderSizePixel = 0,
	}, hit)
	circle(rail)
	outline(rail, Theme.Stroke, 1, 0.5)
	local fill = new("Frame", {
		Size = UDim2.fromScale(0, 1), BackgroundColor3 = WHITE, BorderSizePixel = 0,
	}, rail)
	circle(fill)
	gradient(fill, Theme.AccentDark, Theme.AccentSoft, 0)
	local knob = new("Frame", {
		Name = "Knob", AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(1, 0.5),
		Size = UDim2.fromOffset(16, 16), BackgroundColor3 = WHITE, BorderSizePixel = 0, ZIndex = 3,
	}, fill)
	circle(knob)
	outline(knob, Theme.Accent, 2, 0)
	return hit, fill
end

-- Drag handling for a slider bar. Returns a setter (visual only, no callback).
local function bindSlider(bar, fill, scroller, min, max, step, initial, onChange)
	local value = math.clamp(initial, min, max)
	local dragging = false
	local knob = fill:FindFirstChild("Knob")
	local function visual(v, animate)
		local size = UDim2.new(math.clamp((v - min) / (max - min), 0, 1), 0, 1, 0)
		if animate then tween(fill, TI_FAST, { Size = size }) else fill.Size = size end
	end
	visual(value, false)
	local function fromInput(input)
		local width = bar.AbsoluteSize.X
		if width <= 0 then return end
		local v = snapValue(min, max, step, (input.Position.X - bar.AbsolutePosition.X) / width)
		if v ~= value then
			value = v
			visual(v, false)
			playSfx("tick", 0.75 + 0.9 * ((v - min) / math.max(max - min, 1e-9)))
			onChange(v)
		end
	end
	local function stop()
		if dragging then
			dragging = false
			scroller.ScrollingEnabled = true
			if knob then tween(knob, TI_FAST, { Size = UDim2.fromOffset(16, 16) }) end
		end
	end
	bar.InputBegan:Connect(function(input)
		local t = input.UserInputType
		if t == Enum.UserInputType.MouseButton1 or t == Enum.UserInputType.Touch then
			dragging = true
			scroller.ScrollingEnabled = false -- keep the page from scrolling while sliding
			playSfx("click", 1.2, 0.8)
			if knob then tween(knob, TI_POP, { Size = UDim2.fromOffset(22, 22) }) end
			fromInput(input)
			input.Changed:Connect(function()
				if input.UserInputState == Enum.UserInputState.End then stop() end
			end)
		end
	end)
	track(UserInputService.InputChanged:Connect(function(input)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement
			or input.UserInputType == Enum.UserInputType.Touch) then
			fromInput(input)
		end
	end))
	track(UserInputService.InputEnded:Connect(function(input)
		local t = input.UserInputType
		if t == Enum.UserInputType.MouseButton1 or t == Enum.UserInputType.Touch then stop() end
	end))
	return function(v)
		value = math.clamp(v, min, max)
		visual(value, true)
	end
end

local function createUI()
	local UI = { Flags = {}, Controls = {}, Visible = false, SnowOn = Settings.Snow }
	local gui = makeGui("OnyxUI")
	local holder, root, scale, glow
	local keybinds = {}
	local listening = false

	-- snow: one layer over the whole screen (behind the window), more layers are added by the window
	local snows = { makeSnow(gui, 70, 2, 6, false) }
	local function applySnow()
		local on = UI.Visible and UI.SnowOn
		for _, s in ipairs(snows) do s:SetOn(on) end
	end

	-- toast notifications (top right)
	local toasts = new("Frame", {
		Name = "Toasts", AnchorPoint = Vector2.new(1, 0), Position = UDim2.new(1, -12, 0, 60),
		Size = UDim2.fromOffset(280, 400), BackgroundTransparency = 1,
	}, gui)
	new("UIListLayout", {
		Padding = UDim.new(0, 8), HorizontalAlignment = Enum.HorizontalAlignment.Right,
		SortOrder = Enum.SortOrder.LayoutOrder,
	}, toasts)

	function UI:Notify(opts)
		local duration = opts.Duration or 5
		playSfx("notify")
		local wrap = new("Frame", {
			Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1,
		}, toasts)
		local card = new("Frame", {
			Position = UDim2.fromOffset(300, 0), Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y,
			BackgroundColor3 = Theme.Bg1, BackgroundTransparency = 0, BorderSizePixel = 0, ClipsDescendants = true,
		}, wrap)
		corner(card, 12)
		outline(card, Theme.Accent, 1.5, 0.05)
		gradient(card, Theme.Bg1, Theme.Bg2, 100)
		local stripe = new("Frame", {
			Size = UDim2.new(0, 4, 1, 0), BackgroundColor3 = WHITE, BorderSizePixel = 0,
		}, card)
		gradient(stripe, Theme.AccentSoft, Theme.AccentDark, 90)
		local body = new("Frame", {
			Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1,
		}, card)
		new("UIPadding", {
			PaddingTop = UDim.new(0, 10), PaddingBottom = UDim.new(0, 0),
			PaddingLeft = UDim.new(0, 16), PaddingRight = UDim.new(0, 12),
		}, body)
		new("UIListLayout", { Padding = UDim.new(0, 3), SortOrder = Enum.SortOrder.LayoutOrder }, body)
		new("TextLabel", {
			Size = UDim2.new(1, 0, 0, 16), BackgroundTransparency = 1, Text = opts.Title or "Onyx",
			Font = Enum.Font.GothamBold, TextSize = 14, TextColor3 = Theme.AccentSoft,
			TextXAlignment = Enum.TextXAlignment.Left, LayoutOrder = 1,
		}, body)
		new("TextLabel", {
			Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1,
			Text = opts.Content or "", TextWrapped = true, Font = Enum.Font.Gotham, TextSize = 13,
			TextColor3 = Theme.Text, TextXAlignment = Enum.TextXAlignment.Left,
			TextYAlignment = Enum.TextYAlignment.Top, LayoutOrder = 2,
		}, body)
		local timer = new("Frame", {
			Size = UDim2.new(1, 0, 0, 3), BackgroundTransparency = 1, LayoutOrder = 3,
		}, body)
		local timerFill = new("Frame", {
			Size = UDim2.fromScale(1, 1), BackgroundColor3 = WHITE, BorderSizePixel = 0,
		}, timer)
		gradient(timerFill, Theme.AccentDark, Theme.AccentSoft, 0)
		tween(card, TI_POP, { Position = UDim2.fromOffset(0, 0) })
		tween(timerFill, TweenInfo.new(duration, Enum.EasingStyle.Linear), { Size = UDim2.fromScale(0, 1) })
		task.delay(duration, function()
			if not card.Parent then return end
			tween(card, TI_MED, { Position = UDim2.fromOffset(300, 0), BackgroundTransparency = 1 })
			task.delay(0.3, function() wrap:Destroy() end)
		end)
	end

	local function openRing()
		if not holder then return end
		local c = holder.AbsolutePosition + holder.AbsoluteSize / 2
		local ring = new("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(c.X, c.Y),
			Size = UDim2.fromOffset(60, 60), BackgroundTransparency = 1, ZIndex = 0,
		}, gui)
		circle(ring)
		local st = outline(ring, Theme.AccentSoft, 3, 0.15)
		local info = TweenInfo.new(0.7, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
		local big = holder.AbsoluteSize.X * 1.4
		tween(ring, info, { Size = UDim2.fromOffset(big, big) })
		tween(st, info, { Transparency = 1, Thickness = 1 })
		task.delay(0.8, function() ring:Destroy() end)
	end

	function UI:SetVisibility(v)
		local want = v and true or false
		if want ~= UI.Visible then playSfx(want and "open" or "close") end
		UI.Visible = want
		applySnow()
		if not holder then return end
		if UI.Visible then
			holder.Visible = true
			openRing()
			tween(scale, TI_POP, { Scale = 1 })
			tween(root, TI_MED, { GroupTransparency = 0 })
			tween(glow, TweenInfo.new(0.5, Enum.EasingStyle.Quad), { GroupTransparency = 0 })
		else
			tween(scale, TI_MED, { Scale = 0.92 })
			tween(glow, TI_FAST, { GroupTransparency = 1 })
			tween(root, TI_MED, { GroupTransparency = 1 }).Completed:Connect(function()
				if not UI.Visible then holder.Visible = false end
			end)
		end
	end

	function UI:SetSnow(v)
		UI.SnowOn = v and true or false
		applySnow()
	end

	function UI:Destroy()
		gui:Destroy()
	end

	-- keybind dispatch + RightShift to show/hide the menu on PC
	track(UserInputService.InputBegan:Connect(function(input, processed)
		if input.UserInputType ~= Enum.UserInputType.Keyboard then return end
		if listening or UserInputService:GetFocusedTextBox() then return end
		if input.KeyCode == Enum.KeyCode.RightShift then
			UI:SetVisibility(not UI.Visible)
			return
		end
		if processed then return end
		for _, entry in ipairs(keybinds) do
			if entry.name == input.KeyCode.Name then fire(entry.callback) end
		end
	end))

	function UI:CreateWindow(opts)
		local camera = workspace.CurrentCamera
		local vp = camera and camera.ViewportSize or Vector2.new(800, 600)
		local width = math.clamp(vp.X * 0.92, 320, 640)
		local height = math.clamp(vp.Y * 0.82, 280, 430)
		local compact = width < 460
		local sideWidth = compact and 104 or 144
		local titleH = 48

		holder = new("Frame", {
			Name = "Window", AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
			Size = UDim2.fromOffset(width, height), BackgroundTransparency = 1, Visible = false,
		}, gui)
		scale = new("UIScale", { Scale = 0.9 }, holder)
		-- tight neon halo around the window edge (the body is opaque, so only the outer ring shows)
		glow = softGlow(holder, Theme.Accent, width + 60, height + 60, 40, 6, 0.55, 30)
		local glowPulse = new("UIScale", { Scale = 1 }, glow)

		root = new("CanvasGroup", {
			Name = "Body", Size = UDim2.fromScale(1, 1), BackgroundColor3 = WHITE,
			BorderSizePixel = 0, GroupTransparency = 1, Active = true,
		}, holder)
		root.BackgroundTransparency = 1
		local bgFill = new("Frame", {
			Size = UDim2.fromScale(1, 1), BackgroundColor3 = WHITE, BorderSizePixel = 0,
		}, root)
		gradient(bgFill, Theme.Bg1, Theme.Bg2, 115)
		corner(root, 16)
		local rim = outline(root, WHITE, 2.5, 0)
		local rimGrad = new("UIGradient", {
			Color = ColorSequence.new({
				ColorSequenceKeypoint.new(0, Theme.AccentSoft), ColorSequenceKeypoint.new(0.35, Theme.AccentDark),
				ColorSequenceKeypoint.new(0.7, Theme.Accent), ColorSequenceKeypoint.new(1, Theme.AccentSoft),
			}),
		}, rim)

		-- background layer: violet haze rising from the bottom, twinkling sparkles, snow
		local fx = new("Frame", {
			Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, ClipsDescendants = true,
		}, root)
		local haze = new("Frame", {
			Size = UDim2.fromScale(1, 1), BackgroundColor3 = Theme.AccentDark, BorderSizePixel = 0,
		}, fx)
		new("UIGradient", {
			Transparency = NumberSequence.new({
				NumberSequenceKeypoint.new(0, 1), NumberSequenceKeypoint.new(0.5, 1), NumberSequenceKeypoint.new(1, 0.7),
			}),
			Rotation = 90,
		}, haze)
		local sparkles = {}
		for i, spec in ipairs({ { 0.1, 0.22 }, { 0.93, 0.3 }, { 0.5, 0.92 }, { 0.97, 0.84 } }) do
			local s = buildSparkle(fx, 18, UDim2.fromScale(spec[1], spec[2]))
			local sc = new("UIScale", { Scale = 0.001 }, s)
			sparkles[i] = { scale = sc, phase = i * 1.9 }
		end
		table.insert(snows, makeSnow(fx, 30, 2, 4, true))
		local embers = makeEmbers(fx, 26)

		-- title bar (drag handle)
		local titleBar = new("Frame", {
			Size = UDim2.new(1, 0, 0, titleH), BackgroundColor3 = WHITE, BackgroundTransparency = 0,
			BorderSizePixel = 0,
		}, root)
		gradient(titleBar, Color3.fromRGB(140, 78, 250), Color3.fromRGB(70, 38, 140), 0)
		-- light sweep crossing the title bar now and then (ZIndex 0 keeps it behind the title text)
		local tShine = new("Frame", {
			Size = UDim2.fromScale(1, 1), BackgroundColor3 = WHITE, BorderSizePixel = 0, ZIndex = 0,
		}, titleBar)
		local tShineGrad = new("UIGradient", {
			Transparency = NumberSequence.new({
				NumberSequenceKeypoint.new(0, 1), NumberSequenceKeypoint.new(0.42, 1),
				NumberSequenceKeypoint.new(0.5, 0.8), NumberSequenceKeypoint.new(0.58, 1),
				NumberSequenceKeypoint.new(1, 1),
			}), Rotation = 18, Offset = Vector2.new(-1.2, 0),
		}, tShine)
		local titleLine = new("Frame", {
			AnchorPoint = Vector2.new(0, 1), Position = UDim2.fromScale(0, 1), Size = UDim2.new(1, 0, 0, 2),
			BackgroundColor3 = WHITE, BorderSizePixel = 0,
		}, titleBar)
		new("UIGradient", {
			Color = ColorSequence.new(Theme.AccentSoft, Theme.Accent),
			Transparency = NumberSequence.new({
				NumberSequenceKeypoint.new(0, 1), NumberSequenceKeypoint.new(0.5, 0), NumberSequenceKeypoint.new(1, 1),
			}),
		}, titleLine)
		buildCrown(titleBar, 32, UDim2.fromOffset(31, titleH / 2 + 1))
		local logo = new("TextLabel", {
			Position = UDim2.fromOffset(54, 0), Size = UDim2.fromOffset(80, titleH), BackgroundTransparency = 1,
			Text = string.upper(opts.Name or "Onyx"), Font = Enum.Font.GothamBlack, TextSize = 23,
			TextColor3 = WHITE, TextXAlignment = Enum.TextXAlignment.Left,
		}, titleBar)
		new("UIStroke", { Color = Color3.fromRGB(90, 34, 190), Thickness = 1.6 }, logo)
		local logoGrad = new("UIGradient", {
			Color = ColorSequence.new({
				ColorSequenceKeypoint.new(0, Theme.Silver), ColorSequenceKeypoint.new(0.42, Theme.Silver),
				ColorSequenceKeypoint.new(0.5, WHITE),
				ColorSequenceKeypoint.new(0.58, Theme.Silver), ColorSequenceKeypoint.new(1, Theme.Silver),
			}),
		}, logo)
		local pill = new("Frame", {
			AnchorPoint = Vector2.new(0, 0.5), Position = UDim2.new(0, 138, 0.5, 1), Size = UDim2.fromOffset(70, 20),
			BackgroundColor3 = WHITE, BorderSizePixel = 0,
		}, titleBar)
		circle(pill)
		gradient(pill, Theme.Accent, Theme.AccentDark, 0)
		new("TextLabel", {
			Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, Text = opts.Version or "BETA",
			Font = Enum.Font.GothamBold, TextSize = 11, TextColor3 = WHITE,
		}, pill)
		if not compact then
			new("TextLabel", {
				Position = UDim2.fromOffset(218, 0), Size = UDim2.new(1, -350, 1, 0), BackgroundTransparency = 1,
				Text = opts.Subtitle or "", Font = Enum.Font.GothamMedium, TextSize = 13,
				TextColor3 = Theme.SubText, TextXAlignment = Enum.TextXAlignment.Left,
				TextTruncate = Enum.TextTruncate.AtEnd,
			}, titleBar)
		end
		local fpsLabel
		if not compact then
			fpsLabel = new("TextLabel", {
				AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, -46, 0.5, 0), Size = UDim2.fromOffset(70, 18),
				BackgroundTransparency = 1, Text = "-- FPS", Font = Enum.Font.GothamMedium, TextSize = 11,
				TextColor3 = Theme.SubText, TextXAlignment = Enum.TextXAlignment.Right,
			}, titleBar)
		end
		local close = new("TextButton", {
			AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, -10, 0.5, 0), Size = UDim2.fromOffset(28, 28),
			BackgroundColor3 = Theme.Element, Text = "X", Font = Enum.Font.GothamBold, TextSize = 13,
			TextColor3 = Theme.Text, AutoButtonColor = false,
		}, titleBar)
		circle(close)
		outline(close, Theme.Stroke, 1, 0.3)
		close.MouseEnter:Connect(function()
			tween(close, TI_FAST, { BackgroundColor3 = Color3.fromRGB(214, 52, 120), Rotation = 90 })
		end)
		close.MouseLeave:Connect(function()
			tween(close, TI_FAST, { BackgroundColor3 = Theme.Element, Rotation = 0 })
		end)
		close.Activated:Connect(function() UI:SetVisibility(false) end)

		local dragging, dragStart, startPos = false, nil, nil
		titleBar.InputBegan:Connect(function(input)
			local t = input.UserInputType
			if t == Enum.UserInputType.MouseButton1 or t == Enum.UserInputType.Touch then
				dragging, dragStart, startPos = true, input.Position, holder.Position
				input.Changed:Connect(function()
					if input.UserInputState == Enum.UserInputState.End then dragging = false end
				end)
			end
		end)
		track(UserInputService.InputChanged:Connect(function(input)
			if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement
				or input.UserInputType == Enum.UserInputType.Touch) then
				local d = input.Position - dragStart
				holder.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + d.X,
					startPos.Y.Scale, startPos.Y.Offset + d.Y)
			end
		end))

		-- sidebar with tab buttons
		local sidebar = new("Frame", {
			Position = UDim2.fromOffset(0, titleH), Size = UDim2.new(0, sideWidth, 1, -titleH),
			BackgroundColor3 = Theme.Sidebar, BackgroundTransparency = 0.2, BorderSizePixel = 0,
		}, root)
		local tabList = new("ScrollingFrame", {
			Size = UDim2.new(1, 0, 1, -58), BackgroundTransparency = 1, BorderSizePixel = 0,
			ScrollBarThickness = 0, CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y,
		}, sidebar)
		new("UIListLayout", { Padding = UDim.new(0, 5), SortOrder = Enum.SortOrder.LayoutOrder }, tabList)
		new("UIPadding", {
			PaddingTop = UDim.new(0, 10), PaddingLeft = UDim.new(0, 10), PaddingRight = UDim.new(0, 10),
		}, tabList)

		-- sidebar footer: who is signed in + how to toggle the menu
		local footer = new("Frame", {
			AnchorPoint = Vector2.new(0, 1), Position = UDim2.new(0, 8, 1, -8), Size = UDim2.new(1, -16, 0, 44),
			BackgroundColor3 = Theme.Bg2, BackgroundTransparency = 0, BorderSizePixel = 0,
		}, sidebar)
		corner(footer, 10)
		outline(footer, Theme.Stroke, 1, 0.4)
		local statusDot = new("Frame", {
			AnchorPoint = Vector2.new(0, 0.5), Position = UDim2.new(0, 9, 0.5, 0), Size = UDim2.fromOffset(8, 8),
			BackgroundColor3 = Color3.fromRGB(120, 255, 190), BorderSizePixel = 0,
		}, footer)
		circle(statusDot)
		new("TextLabel", {
			Position = UDim2.fromOffset(24, 5), Size = UDim2.new(1, -28, 0, 18), BackgroundTransparency = 1,
			Text = player.DisplayName, Font = Enum.Font.GothamBold, TextSize = 12, TextColor3 = Theme.Text,
			TextXAlignment = Enum.TextXAlignment.Left, TextTruncate = Enum.TextTruncate.AtEnd,
		}, footer)
		new("TextLabel", {
			Position = UDim2.fromOffset(24, 22), Size = UDim2.new(1, -28, 0, 16), BackgroundTransparency = 1,
			Text = compact and "Tap O to toggle" or "RightShift toggles", Font = Enum.Font.Gotham, TextSize = 11,
			TextColor3 = Theme.SubText, TextXAlignment = Enum.TextXAlignment.Left,
			TextTruncate = Enum.TextTruncate.AtEnd,
		}, footer)

		local divider = new("Frame", {
			Position = UDim2.fromOffset(sideWidth, titleH), Size = UDim2.new(0, 1, 1, -titleH),
			BackgroundColor3 = WHITE, BorderSizePixel = 0,
		}, root)
		new("UIGradient", {
			Color = ColorSequence.new(Theme.Stroke, Theme.Stroke),
			Transparency = NumberSequence.new({
				NumberSequenceKeypoint.new(0, 0.7), NumberSequenceKeypoint.new(0.5, 0.15), NumberSequenceKeypoint.new(1, 0.7),
			}), Rotation = 90,
		}, divider)

		local content = new("Frame", {
			Position = UDim2.fromOffset(sideWidth + 1, titleH), Size = UDim2.new(1, -(sideWidth + 1), 1, -titleH),
			BackgroundTransparency = 1, ClipsDescendants = true,
		}, root)

		local Window = {}
		local tabs = {}
		local current

		local function setTabLook(rec, active, animate)
			local info = animate and TI_FAST or TweenInfo.new(0)
			tween(rec.pill, info, { BackgroundTransparency = active and 0 or 1 })
			tween(rec.label, info, { TextColor3 = active and WHITE or Theme.SubText })
			tween(rec.icon, info, {
				BackgroundColor3 = active and WHITE or Theme.SubText,
				Rotation = active and 225 or 45,
			})
			tween(rec.bar, animate and TI_MED or info, { Size = UDim2.fromOffset(3, active and 20 or 0) })
		end

		local function activate(rec)
			if current == rec then return end
			local previous = current
			current = rec
			if previous then
				setTabLook(previous, false, true)
				tween(previous.page, TI_FAST, { GroupTransparency = 1 }).Completed:Connect(function()
					if current ~= previous then previous.page.Visible = false end
				end)
			end
			rec.page.Visible = true
			rec.page.Position = UDim2.fromOffset(0, 14)
			tween(rec.page, TI_MED, { Position = UDim2.fromOffset(0, 0), GroupTransparency = 0 })
			setTabLook(rec, true, true)
			-- rows pop in one after another
			if rec.scroller then
				local idx = 0
				for _, child in ipairs(rec.scroller:GetChildren()) do
					if child:IsA("GuiObject") then
						idx = idx + 1
						local sc = child:FindFirstChildOfClass("UIScale") or new("UIScale", { Scale = 1 }, child)
						sc.Scale = 0.9
						task.delay(math.min(idx, 14) * 0.035, function()
							if sc.Parent then tween(sc, TI_POP, { Scale = 1 }) end
						end)
					end
				end
			end
		end

		function Window:CreateTab(name)
			local button = new("TextButton", {
				Size = UDim2.new(1, 0, 0, 36), BackgroundTransparency = 1, AutoButtonColor = false,
				Text = "", LayoutOrder = #tabs + 1,
			}, tabList)
			local pillBg = new("Frame", {
				Size = UDim2.fromScale(1, 1), BackgroundColor3 = WHITE, BackgroundTransparency = 1, BorderSizePixel = 0,
			}, button)
			corner(pillBg, 9)
			gradient(pillBg, Theme.Accent, Theme.AccentDark, 0)
			local bar = new("Frame", {
				AnchorPoint = Vector2.new(0, 0.5), Position = UDim2.new(0, -10, 0.5, 0),
				Size = UDim2.fromOffset(3, 0), BackgroundColor3 = Theme.AccentSoft, BorderSizePixel = 0,
			}, button)
			corner(bar, 2)
			local icon = new("Frame", {
				AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.new(0, 16, 0.5, 0),
				Size = UDim2.fromOffset(8, 8), Rotation = 45, BackgroundColor3 = Theme.SubText, BorderSizePixel = 0,
			}, button)
			corner(icon, 2)
			local label = new("TextLabel", {
				Position = UDim2.fromOffset(32, 0), Size = UDim2.new(1, -36, 1, 0), BackgroundTransparency = 1,
				Text = name, Font = Enum.Font.GothamBold, TextSize = 13, TextColor3 = Theme.SubText,
				TextXAlignment = Enum.TextXAlignment.Left, TextTruncate = Enum.TextTruncate.AtEnd,
			}, button)

			local page = new("CanvasGroup", {
				Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, GroupTransparency = 1, Visible = false,
			}, content)
			local scroller = new("ScrollingFrame", {
				Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, BorderSizePixel = 0,
				ScrollBarThickness = 3, ScrollBarImageColor3 = Theme.AccentSoft,
				CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y,
			}, page)
			new("UIListLayout", { Padding = UDim.new(0, 7), SortOrder = Enum.SortOrder.LayoutOrder }, scroller)
			new("UIPadding", {
				PaddingTop = UDim.new(0, 12), PaddingBottom = UDim.new(0, 14),
				PaddingLeft = UDim.new(0, 12), PaddingRight = UDim.new(0, 14),
			}, scroller)

			-- page heading
			local heading = new("Frame", {
				Size = UDim2.new(1, 0, 0, 30), BackgroundTransparency = 1, LayoutOrder = 0,
			}, scroller)
			new("TextLabel", {
				Size = UDim2.new(1, 0, 0, 24), BackgroundTransparency = 1, Text = string.upper(name),
				Font = Enum.Font.GothamBlack, TextSize = 19, TextColor3 = Theme.Text,
				TextXAlignment = Enum.TextXAlignment.Left,
			}, heading)
			local headLine = new("Frame", {
				AnchorPoint = Vector2.new(0, 1), Position = UDim2.fromScale(0, 1), Size = UDim2.new(1, 0, 0, 2),
				BackgroundColor3 = WHITE, BorderSizePixel = 0,
			}, heading)
			circle(headLine)
			new("UIGradient", {
				Color = ColorSequence.new(Theme.AccentSoft, Theme.Accent),
				Transparency = NumberSequence.new(0, 1),
			}, headLine)

			local rec = { button = button, bar = bar, page = page, pill = pillBg, label = label, icon = icon, scroller = scroller }
			table.insert(tabs, rec)
			button.Activated:Connect(function()
				if current ~= rec then playSfx("tab") end
				activate(rec)
			end)
			button.MouseEnter:Connect(function()
				if current ~= rec then
					playSfx("hover")
					tween(pillBg, TI_FAST, { BackgroundTransparency = 0.8 })
				end
				tween(label, TI_FAST, { Position = UDim2.fromOffset(37, 0) })
			end)
			button.MouseLeave:Connect(function()
				if current ~= rec then tween(pillBg, TI_FAST, { BackgroundTransparency = 1 }) end
				tween(label, TI_FAST, { Position = UDim2.fromOffset(32, 0) })
			end)
			if not current then activate(rec) end

			local tab = {}
			local order = 0

			-- Rows share one look: opaque rounded card with a violet outline that lights up on hover.
			local function addRow(height, asButton, ownHover)
				order += 1
				local props = {
					Size = UDim2.new(1, 0, 0, height), BackgroundColor3 = Theme.Element,
					BorderSizePixel = 0, LayoutOrder = order, ClipsDescendants = true,
				}
				if asButton then
					props.Text = ""
					props.AutoButtonColor = false
				end
				local r = new(asButton and "TextButton" or "Frame", props, scroller)
				corner(r, 10)
				local pop = new("UIScale", { Scale = 1 }, r)
				local edge = outline(r, Theme.Stroke, 1, 0.45)
				if asButton then
					r.InputBegan:Connect(function(input)
						local t = input.UserInputType
						if t == Enum.UserInputType.MouseButton1 or t == Enum.UserInputType.Touch then
							tween(pop, TweenInfo.new(0.08), { Scale = 0.97 })
						end
					end)
					r.InputEnded:Connect(function() tween(pop, TI_POP, { Scale = 1 }) end)
					r.MouseEnter:Connect(function()
						playSfx("hover")
						if not ownHover then tween(r, TI_FAST, { BackgroundColor3 = Theme.ElementHi }) end
						tween(edge, TI_FAST, { Transparency = 0.05 })
					end)
					r.MouseLeave:Connect(function()
						if not ownHover then tween(r, TI_FAST, { BackgroundColor3 = Theme.Element }) end
						tween(edge, TI_FAST, { Transparency = 0.45 })
					end)
				end
				return r, edge
			end

			function tab:CreateSection(text)
				order += 1
				local row = new("Frame", {
					Size = UDim2.new(1, 0, 0, 24), BackgroundTransparency = 1, LayoutOrder = order,
				}, scroller)
				local gem = new("Frame", {
					AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.new(0, 6, 0.5, 0), Size = UDim2.fromOffset(7, 7),
					Rotation = 45, BackgroundColor3 = Theme.AccentSoft, BorderSizePixel = 0,
				}, row)
				corner(gem, 1)
				local title = new("TextLabel", {
					Position = UDim2.fromOffset(18, 0), Size = UDim2.new(0, 0, 1, 0), AutomaticSize = Enum.AutomaticSize.X,
					BackgroundTransparency = 1, Text = string.upper(text), Font = Enum.Font.GothamBold, TextSize = 12,
					TextColor3 = Theme.AccentSoft, TextXAlignment = Enum.TextXAlignment.Left,
				}, row)
				local line = new("Frame", {
					AnchorPoint = Vector2.new(0, 0.5), Position = UDim2.new(0, 120, 0.5, 0),
					Size = UDim2.new(1, -120, 0, 1), BackgroundColor3 = WHITE, BorderSizePixel = 0,
				}, row)
				new("UIGradient", {
					Color = ColorSequence.new(Theme.AccentSoft, Theme.Accent),
					Transparency = NumberSequence.new(0.2, 1),
				}, line)
				local function place()
					local x = 18 + title.AbsoluteSize.X + 10
					line.Position = UDim2.new(0, x, 0.5, 0)
					line.Size = UDim2.new(1, -x, 0, 1)
				end
				title:GetPropertyChangedSignal("AbsoluteSize"):Connect(place)
				place()
				return row
			end

			function tab:CreateParagraph(o)
				order += 1
				local r = new("Frame", {
					Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y,
					BackgroundColor3 = Theme.Element, BorderSizePixel = 0, LayoutOrder = order,
				}, scroller)
				corner(r, 10)
				outline(r, Theme.Stroke, 1, 0.45)
				local stripe = new("Frame", {
					Size = UDim2.new(0, 4, 1, 0), BackgroundColor3 = WHITE, BorderSizePixel = 0,
				}, r)
				gradient(stripe, Theme.AccentSoft, Theme.AccentDark, 90)
				local body = new("Frame", {
					Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1,
				}, r)
				new("UIPadding", {
					PaddingTop = UDim.new(0, 11), PaddingBottom = UDim.new(0, 11),
					PaddingLeft = UDim.new(0, 16), PaddingRight = UDim.new(0, 12),
				}, body)
				new("UIListLayout", { Padding = UDim.new(0, 4), SortOrder = Enum.SortOrder.LayoutOrder }, body)
				local titleLabel = new("TextLabel", {
					Size = UDim2.new(1, 0, 0, 18), BackgroundTransparency = 1, Text = o.Title or "",
					Font = Enum.Font.GothamBold, TextSize = 14, TextColor3 = Theme.Text,
					TextXAlignment = Enum.TextXAlignment.Left, LayoutOrder = 1,
				}, body)
				local bodyLabel = new("TextLabel", {
					Size = UDim2.new(1, 0, 0, 0), AutomaticSize = Enum.AutomaticSize.Y, BackgroundTransparency = 1,
					Text = o.Content or "", TextWrapped = true, Font = Enum.Font.Gotham, TextSize = 13,
					TextColor3 = Theme.SubText, TextXAlignment = Enum.TextXAlignment.Left,
					TextYAlignment = Enum.TextYAlignment.Top, LayoutOrder = 2,
				}, body)
				local obj = {}
				function obj:SetTitle(text) titleLabel.Text = text end
				function obj:SetContent(text) bodyLabel.Text = text end
				return obj
			end

			function tab:CreateButton(o)
				local r = addRow(40, true, true)
				r.BackgroundColor3 = WHITE
				new("UIGradient", { Color = ColorSequence.new(Theme.Accent, Theme.AccentDark), Rotation = 0 }, r)
				local shine = new("Frame", {
					Size = UDim2.fromScale(1, 1), BackgroundColor3 = WHITE, BorderSizePixel = 0, ZIndex = 4,
				}, r)
				local shineGrad = new("UIGradient", {
					Transparency = NumberSequence.new({
						NumberSequenceKeypoint.new(0, 1), NumberSequenceKeypoint.new(0.4, 1),
						NumberSequenceKeypoint.new(0.5, 0.55), NumberSequenceKeypoint.new(0.6, 1),
						NumberSequenceKeypoint.new(1, 1),
					}), Rotation = 20, Offset = Vector2.new(-1, 0),
				}, shine)
				local function sweep()
					shineGrad.Offset = Vector2.new(-1, 0)
					tween(shineGrad, TweenInfo.new(0.6, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
						{ Offset = Vector2.new(1, 0) })
				end
				r.MouseEnter:Connect(function()
					tween(r, TI_FAST, { BackgroundColor3 = Color3.fromRGB(236, 220, 255) })
					sweep()
				end)
				r.MouseLeave:Connect(function() tween(r, TI_FAST, { BackgroundColor3 = WHITE }) end)
				new("TextLabel", {
					Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, Text = o.Name,
					Font = Enum.Font.GothamBold, TextSize = 14, TextColor3 = WHITE, ZIndex = 6,
				}, r)
				r.Activated:Connect(function(input)
					playSfx("click")
					sweep()
					ripple(r, input)
					fire(o.Callback)
				end)
			end

			function tab:CreateToggle(o)
				local state = o.CurrentValue and true or false
				local r, edge = addRow(42, true)
				rowLabel(r, o.Name, 64)
				local stripe = new("Frame", {
					AnchorPoint = Vector2.new(0, 0.5), Position = UDim2.new(0, 0, 0.5, 0), Size = UDim2.fromOffset(4, 0),
					BackgroundColor3 = WHITE, BorderSizePixel = 0,
				}, r)
				gradient(stripe, Theme.AccentSoft, Theme.Accent, 90)
				local rail = new("Frame", {
					AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, -12, 0.5, 0),
					Size = UDim2.fromOffset(44, 22), BackgroundColor3 = Theme.Off, BorderSizePixel = 0,
				}, r)
				circle(rail)
				outline(rail, Theme.Stroke, 1, 0.5)
				local knob = new("Frame", {
					AnchorPoint = Vector2.new(0, 0.5), Position = UDim2.new(0, 3, 0.5, 0),
					Size = UDim2.fromOffset(16, 16), BackgroundColor3 = WHITE, BorderSizePixel = 0,
				}, rail)
				circle(knob)
				local function render(animate)
					local c = state and Theme.Accent or Theme.Off
					local p = state and UDim2.new(1, -19, 0.5, 0) or UDim2.new(0, 3, 0.5, 0)
					local s = UDim2.fromOffset(4, state and 26 or 0)
					local info = animate and TI_POP or TweenInfo.new(0)
					tween(rail, animate and TI_FAST or info, { BackgroundColor3 = c })
					tween(knob, info, { Position = p })
					tween(stripe, animate and TI_MED or info, { Size = s })
					tween(edge, animate and TI_FAST or info, { Color = state and Theme.AccentSoft or Theme.Stroke })
				end
				render(false)
				local obj = { kind = "toggle" }
				function obj:Set(v)
					state = v and true or false
					render(true)
					if o.Flag then UI.Flags[o.Flag] = { CurrentValue = state } end
					fire(o.Callback, state)
				end
				if o.Flag then
					UI.Flags[o.Flag] = { CurrentValue = state }
					UI.Controls[o.Flag] = obj
				end
				r.Activated:Connect(function()
					local turningOn = not state
					playSfx(turningOn and "on" or "off")
					local kc = Vector2.new(
						rail.AbsolutePosition.X - r.AbsolutePosition.X + (turningOn and rail.AbsoluteSize.X - 11 or 11),
						rail.AbsolutePosition.Y - r.AbsolutePosition.Y + rail.AbsoluteSize.Y / 2)
					pulseRing(r, kc, turningOn and Theme.AccentSoft or Theme.Off)
					if turningOn then sparkBurst(r, kc, 7) end
					obj:Set(turningOn)
				end)
				return obj
			end

			function tab:CreateSlider(o)
				local min, max = o.Range[1], o.Range[2]
				local step = o.Increment or 1
				local suffix = o.Suffix and (" " .. o.Suffix) or ""
				local r = addRow(64, false)
				rowLabel(r, o.Name, 110).Size = UDim2.new(1, -124, 0, 30)
				local chip = new("Frame", {
					AnchorPoint = Vector2.new(1, 0), Position = UDim2.new(1, -12, 0, 6), Size = UDim2.fromOffset(0, 22),
					AutomaticSize = Enum.AutomaticSize.X, BackgroundColor3 = Theme.Bg2, BackgroundTransparency = 0,
					BorderSizePixel = 0,
				}, r)
				circle(chip)
				outline(chip, Theme.Stroke, 1, 0.3)
				new("UIPadding", { PaddingLeft = UDim.new(0, 10), PaddingRight = UDim.new(0, 10) }, chip)
				local chipScale = new("UIScale", { Scale = 1 }, chip)
				local valueLabel = new("TextLabel", {
					Size = UDim2.new(0, 0, 1, 0), AutomaticSize = Enum.AutomaticSize.X, BackgroundTransparency = 1,
					Font = Enum.Font.GothamBold, TextSize = 12, TextColor3 = Theme.AccentSoft,
				}, chip)
				local function show(v) valueLabel.Text = tostring(v) .. suffix end
				local value = math.clamp(o.CurrentValue or min, min, max)
				show(value)
				local hit, fill = makeBar(r, UDim2.fromOffset(14, 36), -28)
				local setVisual = bindSlider(hit, fill, scroller, min, max, step, value, function(v)
					value = v
					show(v)
					chipScale.Scale = 1.15
					tween(chipScale, TI_FAST, { Scale = 1 })
					if o.Flag then UI.Flags[o.Flag] = { CurrentValue = v } end
					fire(o.Callback, v)
				end)
				local obj = { kind = "slider" }
				function obj:Set(v)
					value = snapValue(min, max, step, (math.clamp(v, min, max) - min) / (max - min))
					show(value)
					setVisual(value)
					if o.Flag then UI.Flags[o.Flag] = { CurrentValue = value } end
					fire(o.Callback, value)
				end
				if o.Flag then
					UI.Flags[o.Flag] = { CurrentValue = value }
					UI.Controls[o.Flag] = obj
				end
				return obj
			end

			function tab:CreateKeybind(o)
				local currentKey = o.CurrentKeybind or "None"
				local r = addRow(42, false)
				rowLabel(r, o.Name, 96)
				local keyBtn = new("TextButton", {
					AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, -10, 0.5, 0),
					Size = UDim2.fromOffset(80, 26), BackgroundColor3 = Theme.AccentDark, Text = currentKey,
					Font = Enum.Font.GothamBold, TextSize = 12, TextColor3 = Theme.Text, AutoButtonColor = false,
				}, r)
				corner(keyBtn, 8)
				outline(keyBtn, Theme.AccentSoft, 1, 0.4)
				if o.Flag then UI.Flags[o.Flag] = { CurrentKeybind = currentKey } end
				local entry = { name = currentKey, callback = o.Callback }
				table.insert(keybinds, entry)
				local listenConn
				local function finish(name)
					if listenConn then listenConn:Disconnect() listenConn = nil end
					if name then
						currentKey = name
						entry.name = name
						if o.Flag then UI.Flags[o.Flag] = { CurrentKeybind = name } end
					end
					keyBtn.Text = currentKey
					tween(keyBtn, TI_FAST, { BackgroundColor3 = Theme.AccentDark })
					task.defer(function() listening = false end)
				end
				keyBtn.Activated:Connect(function()
					playSfx("click")
					if listenConn then finish(nil) return end -- tap again to cancel (touch has no keyboard)
					listening = true
					keyBtn.Text = "..."
					tween(keyBtn, TI_FAST, { BackgroundColor3 = Theme.Accent })
					listenConn = UserInputService.InputBegan:Connect(function(input)
						if input.UserInputType ~= Enum.UserInputType.Keyboard then return end
						if input.KeyCode == Enum.KeyCode.Escape then finish(nil) else finish(input.KeyCode.Name) end
					end)
				end)
				local obj = { kind = "keybind" }
				function obj:Set(name) finish(name) end
				if o.Flag then UI.Controls[o.Flag] = obj end
				return obj
			end

			function tab:CreateColorPicker(o)
				local color = o.Color or Color3.new(1, 1, 1)
				local vals = {
					math.floor(color.R * 255 + 0.5), math.floor(color.G * 255 + 0.5), math.floor(color.B * 255 + 0.5),
				}
				local headerH = 42
				local r = addRow(headerH, false)
				local header = new("TextButton", {
					Size = UDim2.new(1, 0, 0, headerH), BackgroundTransparency = 1, Text = "", AutoButtonColor = false,
					ZIndex = 2,
				}, r)
				rowLabel(header, o.Name, 60)
				local swatch = new("Frame", {
					AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, -12, 0, headerH / 2),
					Size = UDim2.fromOffset(38, 20), BackgroundColor3 = color, BorderSizePixel = 0,
				}, r)
				corner(swatch, 6)
				outline(swatch, WHITE, 1.5, 0.35)
				local setters = {}
				local function apply()
					color = Color3.fromRGB(vals[1], vals[2], vals[3])
					swatch.BackgroundColor3 = color
					if o.Flag then UI.Flags[o.Flag] = { CurrentValue = color } end
					fire(o.Callback, color)
				end
				for i, ch in ipairs({ "R", "G", "B" }) do
					local y = headerH + (i - 1) * 28
					new("TextLabel", {
						Position = UDim2.fromOffset(14, y), Size = UDim2.fromOffset(16, 24), BackgroundTransparency = 1,
						Text = ch, Font = Enum.Font.GothamBold, TextSize = 12, TextColor3 = Theme.SubText,
					}, r)
					local hit, fill = makeBar(r, UDim2.fromOffset(36, y), -50)
					setters[i] = bindSlider(hit, fill, scroller, 0, 255, 1, vals[i], function(v)
						vals[i] = v
						apply()
					end)
				end
				local open = false
				header.Activated:Connect(function()
					playSfx("click")
					open = not open
					tween(r, TI_MED, { Size = UDim2.new(1, 0, 0, open and headerH + 92 or headerH) })
				end)
				local obj = { kind = "color" }
				function obj:Set(c)
					vals = { math.floor(c.R * 255 + 0.5), math.floor(c.G * 255 + 0.5), math.floor(c.B * 255 + 0.5) }
					for i = 1, 3 do setters[i](vals[i]) end
					apply()
				end
				if o.Flag then
					UI.Flags[o.Flag] = { CurrentValue = color }
					UI.Controls[o.Flag] = obj
				end
				return obj
			end

			-- Text box (used for the config name).
			function tab:CreateInput(o)
				local r = addRow(42, false)
				rowLabel(r, o.Name, 0).Size = UDim2.new(0.38, -14, 1, 0)
				local box = new("TextBox", {
					AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, -10, 0.5, 0), Size = UDim2.new(0.58, 0, 0, 28),
					BackgroundColor3 = Theme.Bg2, Text = o.Default or "", PlaceholderText = o.Placeholder or "",
					PlaceholderColor3 = Theme.SubText, ClearTextOnFocus = false, Font = Enum.Font.GothamMedium,
					TextSize = 13, TextColor3 = Theme.Text, TextTruncate = Enum.TextTruncate.AtEnd,
				}, r)
				corner(box, 8)
				local edge = outline(box, Theme.Stroke, 1, 0.4)
				box.Focused:Connect(function() tween(edge, TI_FAST, { Transparency = 0, Color = Theme.AccentSoft }) end)
				box.FocusLost:Connect(function()
					tween(edge, TI_FAST, { Transparency = 0.4, Color = Theme.Stroke })
					fire(o.Callback, box.Text)
				end)
				local obj = {}
				function obj:Get() return box.Text end
				function obj:Set(text) box.Text = text or "" end
				return obj
			end

			-- Dropdown with a scrollable option list; Refresh() swaps the options (used for the config list).
			function tab:CreateDropdown(o)
				local headerH, itemH, maxShown = 42, 30, 4
				local options = o.Options or {}
				local selected = o.CurrentOption
				local open = false
				local r = addRow(headerH, false)
				local header = new("TextButton", {
					Size = UDim2.new(1, 0, 0, headerH), BackgroundTransparency = 1, Text = "", AutoButtonColor = false,
					ZIndex = 2,
				}, r)
				rowLabel(header, o.Name, 0).Size = UDim2.new(0.38, -14, 1, 0)
				local valueLabel = new("TextLabel", {
					AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, -34, 0.5, 0), Size = UDim2.new(0.55, -40, 0, 22),
					BackgroundTransparency = 1, Text = selected or "None", Font = Enum.Font.GothamBold, TextSize = 12,
					TextColor3 = Theme.AccentSoft, TextXAlignment = Enum.TextXAlignment.Right,
					TextTruncate = Enum.TextTruncate.AtEnd,
				}, header)
				local arrow = new("TextLabel", {
					AnchorPoint = Vector2.new(1, 0.5), Position = UDim2.new(1, -12, 0.5, 0), Size = UDim2.fromOffset(16, 16),
					BackgroundTransparency = 1, Text = "v", Font = Enum.Font.GothamBold, TextSize = 12,
					TextColor3 = Theme.SubText,
				}, header)
				local list = new("ScrollingFrame", {
					Position = UDim2.fromOffset(8, headerH), Size = UDim2.new(1, -16, 0, 0), BackgroundColor3 = Theme.Bg2,
					BorderSizePixel = 0, ScrollBarThickness = 3, ScrollBarImageColor3 = Theme.AccentSoft,
					CanvasSize = UDim2.new(), AutomaticCanvasSize = Enum.AutomaticSize.Y,
				}, r)
				corner(list, 8)
				new("UIListLayout", { SortOrder = Enum.SortOrder.LayoutOrder }, list)

				local function listHeight() return math.max(1, math.min(#options, maxShown)) * itemH end
				local function resize()
					list.Size = UDim2.new(1, -16, 0, listHeight())
					tween(r, TI_MED, { Size = UDim2.new(1, 0, 0, open and (headerH + listHeight() + 8) or headerH) })
				end
				local function choose(name)
					selected = name
					valueLabel.Text = name or "None"
					fire(o.Callback, name)
				end
				local function rebuild()
					for _, c in ipairs(list:GetChildren()) do
						if c:IsA("TextButton") or c:IsA("TextLabel") then c:Destroy() end
					end
					if #options == 0 then
						new("TextLabel", {
							Size = UDim2.new(1, 0, 0, itemH), BackgroundTransparency = 1, Text = "(none saved yet)",
							Font = Enum.Font.Gotham, TextSize = 12, TextColor3 = Theme.SubText,
						}, list)
					end
					for i, name in ipairs(options) do
						local b = new("TextButton", {
							Size = UDim2.new(1, 0, 0, itemH), BackgroundColor3 = Theme.ElementHi, BackgroundTransparency = 1,
							Text = name, AutoButtonColor = false, Font = Enum.Font.GothamMedium, TextSize = 13,
							TextColor3 = (name == selected) and Theme.AccentSoft or Theme.Text, LayoutOrder = i,
						}, list)
						b.MouseEnter:Connect(function() tween(b, TI_FAST, { BackgroundTransparency = 0.3 }) end)
						b.MouseLeave:Connect(function() tween(b, TI_FAST, { BackgroundTransparency = 1 }) end)
						b.Activated:Connect(function()
							playSfx("tab")
							choose(name)
							open = false
							arrow.Text = "v"
							resize()
							task.defer(rebuild)
						end)
					end
					resize()
				end
				rebuild()
				header.Activated:Connect(function()
					playSfx("click")
					open = not open
					arrow.Text = open and "^" or "v"
					resize()
				end)
				local obj = {}
				function obj:Get() return selected end
				function obj:Set(name)
					selected = name
					valueLabel.Text = name or "None"
					rebuild()
				end
				function obj:Refresh(newOptions, keep)
					options = newOptions or {}
					selected = keep
					if selected and not table.find(options, selected) then selected = nil end
					valueLabel.Text = selected or "None"
					rebuild()
				end
				return obj
			end

			return tab
		end

		-- front snow layer: a few tiny flakes drifting over the content (added last so it sits on top)
		local frontSnow = makeSnow(root, 12, 2, 3, true)
		frontSnow.group.ZIndex = 20
		table.insert(snows, frontSnow)

		local fpsAcc, fpsFrames = 0, 0
		-- one loop drives the idle animation (border sweep, glow breathing, logo shine, sparkles) and all snow
		track(RunService.Heartbeat:Connect(function(dt)
			local t = os.clock()
			for _, s in ipairs(snows) do s:Step(dt, t) end
			embers:Step(dt, t, UI.Visible and Settings.Embers)
			if not UI.Visible then return end
			rimGrad.Rotation = (t * 60) % 360
			tShineGrad.Offset = Vector2.new(((t * 0.3) % 3.2) - 1.4, 0)
			if fpsLabel then
				fpsAcc, fpsFrames = fpsAcc + dt, fpsFrames + 1
				if fpsAcc >= 0.5 then
					fpsLabel.Text = string.format("%d FPS", math.floor(fpsFrames / fpsAcc + 0.5))
					fpsAcc, fpsFrames = 0, 0
				end
			end
			glowPulse.Scale = 1 + 0.03 * math.sin(t * 1.6)
			logoGrad.Offset = Vector2.new((t * 0.5) % 2.6 - 1.3, 0)
			for _, sp in ipairs(sparkles) do
				sp.scale.Scale = math.max(0.001, math.sin(t * 2 + sp.phase) * 1.1)
			end
		end))

		task.defer(function() UI:SetVisibility(true) end)
		return Window
	end

	return UI
end

--// Intro animation: black + violet "ONYX" splash with crown, chain ring, storm clouds and a loading bar.
-- Purely visual (the bar is not tied to real loading work). Tap or click anywhere to skip.
local introGui, introConn
local keyGui

local function runIntro()
	introGui = makeGui("OnyxIntro")
	introGui.DisplayOrder = 10000

	local skipped = false
	local function pause(seconds)
		local untilTime = os.clock() + seconds
		while not skipped and os.clock() < untilTime do task.wait() end
	end

	local camera = workspace.CurrentCamera
	local vp = camera and camera.ViewportSize or Vector2.new(1280, 720)

	local backdrop = new("TextButton", {
		Size = UDim2.fromScale(1, 1), BackgroundColor3 = WHITE, BackgroundTransparency = 1,
		BorderSizePixel = 0, AutoButtonColor = false, Text = "",
	}, introGui)
	gradient(backdrop, Color3.fromRGB(30, 12, 60), Color3.fromRGB(2, 1, 6), 90)
	backdrop.Activated:Connect(function() skipped = true end)

	-- ambient layer: drifting purple storm clouds and twinkling sparkles
	local ambient = new("CanvasGroup", {
		Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, GroupTransparency = 1,
	}, backdrop)
	local clouds = {}
	for i, spec in ipairs({
		{ x = 0.18, y = 0.30, d = 560, color = Color3.fromRGB(120, 44, 235) },
		{ x = 0.82, y = 0.72, d = 640, color = Color3.fromRGB(92, 28, 196) },
		{ x = 0.58, y = 0.12, d = 460, color = Color3.fromRGB(150, 76, 255) },
	}) do
		local cloud = softGlow(ambient, spec.color, spec.d, spec.d, spec.d / 2, 9, 0.5, spec.d * 0.4)
		cloud.GroupTransparency = 0
		cloud.Position = UDim2.fromScale(spec.x, spec.y)
		clouds[i] = { frame = cloud, x = spec.x, y = spec.y, phase = i * 2.1 }
	end
	local sparkles = {}
	for i, spec in ipairs({ { 0.24, 0.20 }, { 0.78, 0.42 }, { 0.70, 0.86 }, { 0.14, 0.72 }, { 0.90, 0.16 } }) do
		local s = buildSparkle(ambient, 26, UDim2.fromScale(spec[1], spec[2]))
		local sc = new("UIScale", { Scale = 0.001 }, s)
		sparkles[i] = { scale = sc, phase = i * 1.7 }
	end

	-- stage: everything in the middle, in a 440x440 box scaled to the screen
	local stage = new("CanvasGroup", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(440, 440), BackgroundTransparency = 1,
	}, backdrop)
	local baseScale = math.clamp(math.min(vp.X, vp.Y) / 560, 0.45, 1.25)
	local stageScale = new("UIScale", { Scale = baseScale * 0.85 }, stage)

	local coreGlow = softGlow(stage, Theme.Accent, 380, 380, 190, 9, 0.5, 150)
	coreGlow.Position = UDim2.fromOffset(220, 220)

	-- ring
	local ring = new("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(220, 220),
		Size = UDim2.fromOffset(0, 0), BackgroundTransparency = 1,
	}, stage)
	circle(ring)
	local ringStroke = outline(ring, WHITE, 2.5, 0)
	local ringGrad = new("UIGradient", {
		Color = ColorSequence.new({
			ColorSequenceKeypoint.new(0, Theme.AccentSoft), ColorSequenceKeypoint.new(0.5, Theme.AccentDark),
			ColorSequenceKeypoint.new(1, Theme.AccentSoft),
		}),
	}, ringStroke)

	-- chain links riding on the ring (alternating flat and edge-on, like real chain)
	local LINK_COUNT, LINK_RADIUS = 26, 170
	local links = {}
	for i = 1, LINK_COUNT do
		local flat = i % 2 == 0
		local link = new("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(220, 220),
			Size = UDim2.fromOffset(0, 0), BackgroundTransparency = 1,
		}, stage)
		corner(link, 6)
		outline(link, flat and Theme.AccentSoft or Theme.Accent, 2, 0.1)
		links[i] = { frame = link, w = flat and 26 or 14, h = flat and 13 or 9 }
	end

	-- crown
	local crownHolder = new("CanvasGroup", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(220, 60),
		Size = UDim2.fromOffset(170, 110), BackgroundTransparency = 1, GroupTransparency = 1,
	}, stage)
	buildCrown(crownHolder, 140, UDim2.fromOffset(85, 55))

	-- ONYX letters: silver metal with a violet outline, like the logo
	local letterSeq = ColorSequence.new({
		ColorSequenceKeypoint.new(0, Theme.Silver),
		ColorSequenceKeypoint.new(0.4, Theme.Silver),
		ColorSequenceKeypoint.new(0.5, WHITE),
		ColorSequenceKeypoint.new(0.6, Theme.Silver),
		ColorSequenceKeypoint.new(1, Theme.Silver),
	})
	local letters = {}
	for i, ch in ipairs({ "O", "N", "Y", "X" }) do
		local x = 220 + (i - 2.5) * 80
		local label = new("TextLabel", {
			AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(x, 232),
			Size = UDim2.fromOffset(80, 100), BackgroundTransparency = 1, Text = ch,
			Font = Enum.Font.GothamBlack, TextSize = 88, TextColor3 = WHITE, TextTransparency = 1,
		}, stage)
		local grad = new("UIGradient", { Color = letterSeq, Offset = Vector2.new(-1.2, 0) }, label)
		local stroke = new("UIStroke", {
			Color = Color3.fromRGB(120, 50, 235), Thickness = 3.5, Transparency = 1,
		}, label)
		local pop = new("UIScale", { Scale = 1.6 }, label)
		letters[i] = { label = label, grad = grad, stroke = stroke, pop = pop, x = x }
	end

	-- optional uploaded logo replaces the drawn crown + letters
	local logoImg
	if LOGO_IMAGE ~= "" then
		logoImg = new("ImageLabel", {
			AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(220, 185), Size = UDim2.fromOffset(240, 240),
			BackgroundTransparency = 1, Image = LOGO_IMAGE, ImageTransparency = 1, ZIndex = 3,
		}, stage)
		circle(logoImg)
		crownHolder.Visible = false
		for _, l in ipairs(letters) do l.label.Visible = false end
	end

	local subtitle = new("TextLabel", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(220, 300), Size = UDim2.fromOffset(400, 20),
		BackgroundTransparency = 1, Text = "B A S K E T B A L L   L E G E N D S", Font = Enum.Font.GothamMedium,
		TextSize = 12, TextColor3 = Theme.SubText, TextTransparency = 1, ZIndex = 4,
	}, stage)

	-- loading bar + status
	local barTrack = new("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(220, 334), Size = UDim2.fromOffset(0, 6),
		BackgroundColor3 = Color3.fromRGB(30, 16, 60), BorderSizePixel = 0, ZIndex = 4,
	}, stage)
	circle(barTrack)
	outline(barTrack, Theme.Stroke, 1, 0.3)
	local fill = new("Frame", {
		Size = UDim2.fromScale(0, 1), BackgroundColor3 = WHITE, BorderSizePixel = 0,
	}, barTrack)
	circle(fill)
	gradient(fill, Theme.AccentDark, Theme.AccentSoft, 0)
	local status = new("TextLabel", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromOffset(220, 358), Size = UDim2.fromOffset(300, 16),
		BackgroundTransparency = 1, Text = "", Font = Enum.Font.GothamMedium, TextSize = 12,
		TextColor3 = Theme.AccentSoft, TextTransparency = 1, ZIndex = 4,
	}, stage)

	local function shockwave(diameter)
		playSfx("open", 0.7, 1.2)
		local wave = new("Frame", {
			AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
			Size = UDim2.fromOffset(80, 80), BackgroundTransparency = 1,
		}, backdrop)
		circle(wave)
		local stroke = outline(wave, Theme.AccentSoft, 3, 0.1)
		local info = TweenInfo.new(0.9, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
		tween(wave, info, { Size = UDim2.fromOffset(diameter, diameter) })
		tween(stroke, info, { Transparency = 1, Thickness = 1 })
		task.delay(1, function() wave:Destroy() end)
	end

	-- per-frame motion: spinning chain, rotating ring gradient, drifting clouds, twinkles
	local startTime = os.clock()
	introConn = RunService.RenderStepped:Connect(function()
		local t = os.clock() - startTime
		for i, l in ipairs(links) do
			local a = math.rad((i - 1) * (360 / LINK_COUNT) + t * 16)
			l.frame.Position = UDim2.fromOffset(220 + math.cos(a) * LINK_RADIUS, 220 + math.sin(a) * LINK_RADIUS)
			l.frame.Rotation = math.deg(a) + 90
		end
		ringGrad.Rotation = (t * 120) % 360
		for _, c in ipairs(clouds) do
			c.frame.Position = UDim2.fromScale(c.x + math.sin(t * 0.4 + c.phase) * 0.03, c.y + math.cos(t * 0.33 + c.phase) * 0.03)
		end
		for _, s in ipairs(sparkles) do
			s.scale.Scale = math.max(0.001, math.sin(t * 2.2 + s.phase) * 1.1)
		end
	end)

	local function ease(a) return 1 - (1 - a) ^ 3 end

	-- act 1: backdrop and ring
	tween(backdrop, TweenInfo.new(0.5), { BackgroundTransparency = 0.02 })
	tween(ambient, TweenInfo.new(0.9), { GroupTransparency = 0 })
	tween(stageScale, TweenInfo.new(1.2, Enum.EasingStyle.Quint, Enum.EasingDirection.Out), { Scale = baseScale })
	tween(coreGlow, TweenInfo.new(1.2), { GroupTransparency = 0 })
	pause(0.25)
	tween(ring, TweenInfo.new(0.9, Enum.EasingStyle.Quint, Enum.EasingDirection.Out), { Size = UDim2.fromOffset(340, 340) })
	for i, l in ipairs(links) do
		task.delay(0.1 + i * 0.02, function()
			if l.frame.Parent then tween(l.frame, TI_POP, { Size = UDim2.fromOffset(l.w, l.h) }) end
		end)
	end
	pause(0.7)

	-- act 2: crown drops in, then the letters slam in one by one
	tween(crownHolder, TweenInfo.new(0.55, Enum.EasingStyle.Back, Enum.EasingDirection.Out),
		{ Position = UDim2.fromOffset(220, 128), GroupTransparency = 0 })
	if logoImg then tween(logoImg, TweenInfo.new(0.7), { ImageTransparency = 0 }) end
	pause(0.45)
	for i, l in ipairs(letters) do
		playSfx("tab", 0.85 + i * 0.12)
		tween(l.label, TweenInfo.new(0.35), { TextTransparency = 0 })
		tween(l.stroke, TweenInfo.new(0.35), { Transparency = 0.05 })
		tween(l.pop, TweenInfo.new(0.45, Enum.EasingStyle.Back, Enum.EasingDirection.Out), { Scale = 1 })
		pause(0.12)
	end
	shockwave(math.max(vp.X, vp.Y) * 1.1)
	pause(0.15)
	for i, l in ipairs(letters) do
		task.delay(i * 0.12, function()
			if l.label.Parent then
				tween(l.grad, TweenInfo.new(0.9, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut),
					{ Offset = Vector2.new(1.2, 0) })
			end
		end)
	end
	tween(subtitle, TweenInfo.new(0.6), { TextTransparency = 0.05 })
	tween(barTrack, TI_MED, { Size = UDim2.fromOffset(240, 6) })
	tween(status, TweenInfo.new(0.4), { TextTransparency = 0 })

	-- act 3: loading bar
	local stages = {
		{ 0.00, "Initializing" }, { 0.30, "Loading modules" }, { 0.62, "Building interface" }, { 0.90, "Almost ready" },
	}
	local barTime = 1.5
	local barStart = os.clock()
	while not skipped do
		local a = math.clamp((os.clock() - barStart) / barTime, 0, 1)
		fill.Size = UDim2.fromScale(ease(a), 1)
		local label = stages[1][2]
		for _, st in ipairs(stages) do
			if a >= st[1] then label = st[2] end
		end
		status.Text = string.format("%s  %d%%", label, math.floor(ease(a) * 100))
		if a >= 1 then break end
		task.wait()
	end
	fill.Size = UDim2.fromScale(1, 1)
	status.Text = "Ready  100%"
	playSfx("success")
	tween(coreGlow, TweenInfo.new(0.3), { GroupTransparency = 0.35 })
	pause(0.4)

	-- act 4: outro
	local out = TweenInfo.new(0.5, Enum.EasingStyle.Quad, Enum.EasingDirection.In)
	tween(stage, out, { GroupTransparency = 1 })
	tween(stageScale, out, { Scale = baseScale * 1.3 })
	tween(ambient, out, { GroupTransparency = 1 })
	tween(backdrop, out, { BackgroundTransparency = 1 })
	task.wait(0.55)
end

local function playIntro()
	if not SHOW_INTRO then return end
	local ok, err = pcall(runIntro)
	if not ok then warn("[Onyx] intro failed:", err) end
	if introConn then introConn:Disconnect() introConn = nil end
	if introGui then introGui:Destroy() introGui = nil end
end

local restoreSpoofFn -- assigned by the Spoof code below

--// Unload (single cleanup path, also used when a newer copy of the script starts)
local function unloadAll()
	if unloaded then return end
	unloaded = true
	Settings.StealHitbox = false
	Settings.AutoGuard = false
	pcall(releaseGuard)
	pcall(restoreHitbox)
	if restoreSpoofFn then pcall(restoreSpoofFn) end
	for _, c in ipairs(connections) do pcall(function() c:Disconnect() end) end
	table.clear(connections)
	if introConn then introConn:Disconnect() introConn = nil end
	if introGui then introGui:Destroy() introGui = nil end
	if keyGui then keyGui:Destroy() keyGui = nil end
	if sfxFolder then sfxFolder:Destroy() sfxFolder = nil end
	if overlay then overlay:Destroy() end
	if linkGui then linkGui:Destroy() end
	if OnyxUI then OnyxUI:Destroy() end
	if genv.__OnyxUnload == unloadAll then genv.__OnyxUnload = nil end
end
genv.__OnyxUnload = unloadAll

--// Configuration files: <workspace>/OnyxBL/configs/<name>.json, autoload name in OnyxBL/autoload.txt
local ROOT_DIR = "OnyxBL"
local CFG_DIR = ROOT_DIR .. "/configs"
local AUTOLOAD_FILE = ROOT_DIR .. "/autoload.txt"

local fsOk = type(isfolder) == "function" and type(makefolder) == "function" and type(writefile) == "function"
	and type(readfile) == "function" and type(isfile) == "function" and type(listfiles) == "function"
	and type(delfile) == "function"

local function ensureDirs()
	if not isfolder(ROOT_DIR) then makefolder(ROOT_DIR) end
	if not isfolder(CFG_DIR) then makefolder(CFG_DIR) end
end

local function cfgPath(name)
	return CFG_DIR .. "/" .. name .. ".json"
end

-- Letters, digits, spaces, "-" and "_" only, max 32 characters; nil if nothing is left.
local function sanitizeName(text)
	text = tostring(text or ""):gsub("[^%w%s%-_]", "")
	text = text:gsub("^%s+", ""):gsub("%s+$", "")
	text = text:sub(1, 32)
	if text == "" then return nil end
	return text
end

local function listConfigs()
	local names = {}
	if not fsOk then return names end
	local ok, files = pcall(function()
		ensureDirs()
		return listfiles(CFG_DIR)
	end)
	if not ok or type(files) ~= "table" then return names end
	for _, path in ipairs(files) do
		local name = tostring(path):match("([^/\\]+)%.json$")
		if name then table.insert(names, name) end
	end
	table.sort(names, function(a, b) return a:lower() < b:lower() end)
	return names
end

local function configExists(name)
	if not fsOk then return false end
	local ok, exists = pcall(isfile, cfgPath(name))
	return ok and exists == true
end

-- Collects every flagged control of the UI (toggles, sliders, color, keybinds) into plain data.
local function collectConfig()
	local values = {}
	for flag, ctl in pairs(OnyxUI.Controls) do
		local f = OnyxUI.Flags[flag]
		if f then
			if ctl.kind == "keybind" then
				values[flag] = f.CurrentKeybind
			elseif ctl.kind == "color" then
				local c = f.CurrentValue
				values[flag] = { math.floor(c.R * 255 + 0.5), math.floor(c.G * 255 + 0.5), math.floor(c.B * 255 + 0.5) }
			else
				values[flag] = f.CurrentValue
			end
		end
	end
	return { version = 1, values = values }
end

-- Creates the file or replaces an existing one with the current settings.
local function writeConfig(name)
	if not fsOk then return false, "This executor has no file functions (writefile/readfile/listfiles/delfile)." end
	local ok, err = pcall(function()
		ensureDirs()
		writefile(cfgPath(name), HttpService:JSONEncode(collectConfig()))
	end)
	if not ok then return false, tostring(err) end
	return true
end

-- Reads a config and applies every value that matches a control and has the right type.
local function loadConfig(name)
	if not fsOk then return false, "This executor has no file functions." end
	if not configExists(name) then return false, "Config '" .. name .. "' was not found." end
	local okRead, raw = pcall(readfile, cfgPath(name))
	if not okRead or type(raw) ~= "string" then return false, "Could not read the config file." end
	local okJson, data = pcall(function() return HttpService:JSONDecode(raw) end)
	if not okJson or type(data) ~= "table" or type(data.values) ~= "table" then
		return false, "Config file is corrupt."
	end
	local applied = 0
	for flag, value in pairs(data.values) do
		local ctl = OnyxUI.Controls[flag]
		if ctl then
			if ctl.kind == "toggle" and type(value) == "boolean" then
				ctl:Set(value)
				applied += 1
			elseif ctl.kind == "slider" and type(value) == "number" and value == value then
				ctl:Set(value)
				applied += 1
			elseif ctl.kind == "color" and type(value) == "table"
				and type(value[1]) == "number" and type(value[2]) == "number" and type(value[3]) == "number" then
				ctl:Set(Color3.fromRGB(math.clamp(value[1], 0, 255), math.clamp(value[2], 0, 255), math.clamp(value[3], 0, 255)))
				applied += 1
			elseif ctl.kind == "keybind" and type(value) == "string" and (pcall(function() return Enum.KeyCode[value] end)) then
				ctl:Set(value)
				applied += 1
			end
		end
	end
	return true, string.format("Applied %d settings from '%s'.", applied, name)
end

local function readAutoload()
	if not fsOk then return nil end
	local okExists, exists = pcall(isfile, AUTOLOAD_FILE)
	if not okExists or not exists then return nil end
	local okRead, raw = pcall(readfile, AUTOLOAD_FILE)
	if not okRead then return nil end
	return sanitizeName(raw)
end

-- name = nil clears the autoload.
local function writeAutoload(name)
	if not fsOk then return false end
	return (pcall(function()
		ensureDirs()
		if name then
			writefile(AUTOLOAD_FILE, name)
		elseif isfile(AUTOLOAD_FILE) then
			delfile(AUTOLOAD_FILE)
		end
	end))
end

-- Re-run after a server switch: queue this script for the next teleport (needs RELOAD_SOURCE).
local queueTeleport = (type(queue_on_teleport) == "function" and queue_on_teleport)
	or (type(syn) == "table" and type(syn.queue_on_teleport) == "function" and syn.queue_on_teleport)
	or (type(fluxus) == "table" and type(fluxus.queue_on_teleport) == "function" and fluxus.queue_on_teleport)
local reloadQueued = false
if RELOAD_SOURCE ~= "" and queueTeleport then
	reloadQueued = (pcall(queueTeleport, RELOAD_SOURCE))
end

--// Spoof (local only): shows another Roblox user's avatar and name on YOUR client.
-- Other players are not told; they still see your real avatar and name. Needs only a user ID.
-- Name changes are done by rewriting text on your own screen: your character, the game's GUI (PlayerGui)
-- and Roblox's own menus (CoreGui: player list, People page, chat). Avatar thumbnails that use your
-- user id are swapped the same way.
local Spoof = {
	active = false, busy = false, scanning = false,
	userId = nil, username = nil, shownName = nil, desc = nil,
	originalDesc = nil, avatarChanged = false, avatarMethod = nil, avatarNote = nil, descErr = nil, clone = nil, realHumDisplay = nil,
	realId = player.UserId, realName = player.Name, realDisplay = player.DisplayName,
	realStr = string.format("%d", player.UserId), newStr = nil,
	textCount = 0, imageCount = 0,
	labels = setmetatable({}, { __mode = "k" }),    -- [TextLabel/TextButton] = text before we changed it
	images = setmetatable({}, { __mode = "k" }),    -- [ImageLabel/ImageButton] = image before we changed it
	produced = setmetatable({}, { __mode = "k" }),  -- [gui object] = the value we wrote (so we never rewrite our own output)
	watched = setmetatable({}, { __mode = "k" }),   -- [root] = true once DescendantAdded is connected
}

local function sanitizeCustomName(text)
	text = tostring(text or ""):gsub("^%s+", ""):gsub("%s+$", "")
	text = text:sub(1, 30)
	if text == "" then return nil end
	return text
end

local function isOurs(inst)
	local g = inst:FindFirstAncestorOfClass("ScreenGui")
	return g ~= nil and g.Name:sub(1, 4) == "Onyx"
end

local function getCoreGui()
	local ok, cg = pcall(function() return game:GetService("CoreGui") end)
	if ok and typeof(cg) == "Instance" then return cg end
	return nil
end

local function applyDescription(hum, d)
	local ok, err = pcall(function() hum:ApplyDescriptionReset(d) end)
	if ok then return true end
	ok, err = pcall(function() hum:ApplyDescription(d) end)
	if ok then return true end
	return false, tostring(err)
end

-- Fields used to check that a HumanoidDescription really took effect on this client.
local CHECK_FIELDS = { "Shirt", "Pants", "GraphicTShirt", "Face" }
local function descriptionMatches(hum, want)
	local ok, have = pcall(function() return hum:GetAppliedDescription() end)
	if not ok or not have then return nil end -- unknown
	for _, f in ipairs(CHECK_FIELDS) do
		local okF, same = pcall(function() return have[f] == want[f] end)
		if okF and not same then return false end
	end
	return true
end

-- Fallback when HumanoidDescription is blocked or reverted: copy clothes, accessories, body colors and
-- face from the target's appearance model onto the current character. Body part meshes are not changed.
local function applyAppearanceFallback(char, hum, userId)
	local ok, model = pcall(function() return Players:GetCharacterAppearanceAsync(userId) end)
	if not ok or typeof(model) ~= "Instance" then
		return false, "GetCharacterAppearanceAsync failed: " .. tostring(model)
	end
	for _, c in ipairs(char:GetChildren()) do
		if c:IsA("Accessory") or c:IsA("Shirt") or c:IsA("Pants") or c:IsA("ShirtGraphic")
			or c:IsA("CharacterMesh") or c:IsA("BodyColors") then
			c:Destroy()
		end
	end
	local head = char:FindFirstChild("Head")
	for _, c in ipairs(model:GetChildren()) do
		if c:IsA("Accessory") then
			pcall(function() hum:AddAccessory(c) end)
		elseif c:IsA("Shirt") or c:IsA("Pants") or c:IsA("ShirtGraphic") or c:IsA("CharacterMesh") or c:IsA("BodyColors") then
			c.Parent = char
		elseif c.Name == "Head" and head then
			local newFace = c:FindFirstChildOfClass("Decal")
			if newFace then
				local oldFace = head:FindFirstChildOfClass("Decal")
				if oldFace then oldFace:Destroy() end
				newFace.Parent = head
			end
		end
	end
	pcall(function() model:Destroy() end)
	return true
end

-- Full body clone. Roblox refuses Humanoid:ApplyDescription on a character the server owns, but allows it on a
-- model this client created. So: copy your character locally, apply the target's whole HumanoidDescription (head,
-- limbs, body colors, scale, face, clothes, accessories) to the copy, hide your real body on your screen only, and
-- make the copy follow your real character every frame (root position + every Motor6D pose, so animations match).
-- Your real character, hitboxes and the game's scripts are not touched.
local function stopClone()
	local c = Spoof.clone
	Spoof.clone = nil
	if not c then return end
	pcall(function() RunService:UnbindFromRenderStep("OnyxSpoofClone") end)
	if c.conn then pcall(function() c.conn:Disconnect() end) end
	if c.model then pcall(function() c.model:Destroy() end) end
	for _, p in ipairs(c.hidden) do
		if p.Parent then pcall(function() p.LocalTransparencyModifier = 0 end) end
	end
end

local function prepareClonePart(p)
	if not p:IsA("BasePart") then return end
	pcall(function()
		p.CanCollide = false
		p.CanQuery = false
		p.CanTouch = false
		p.Massless = true
	end)
end

local function motorKey(m)
	return m.Name .. "|" .. (m.Part1 and m.Part1.Name or "?")
end

local function collectMotors(model)
	local map = {}
	for _, d in ipairs(model:GetDescendants()) do
		if d:IsA("Motor6D") then
			local k = motorKey(d)
			if map[k] == nil then map[k] = d end
		end
	end
	return map
end

local function startClone(char, hum, desc)
	stopClone()
	if not desc then return false, "no HumanoidDescription for the target" end
	local rootR = char:FindFirstChild("HumanoidRootPart")
	if not rootR then return false, "no HumanoidRootPart on your character" end
	pcall(function() char.Archivable = true end)
	local okC, model = pcall(function() return char:Clone() end)
	if not okC or typeof(model) ~= "Instance" then
		return false, "your character could not be cloned (" .. tostring(model) .. ")"
	end
	for _, d in ipairs(model:GetDescendants()) do
		if d:IsA("LuaSourceContainer") or d:IsA("Tool") or d:IsA("Sound") or d:IsA("BillboardGui")
			or d:IsA("SurfaceGui") or d:IsA("ForceField") then
			pcall(function() d:Destroy() end)
		end
	end
	model.Name = "OnyxSpoofBody"
	local cHum = model:FindFirstChildOfClass("Humanoid")
	local cRoot = model:FindFirstChild("HumanoidRootPart")
	if not cHum or not cRoot then
		model:Destroy()
		return false, "the copy has no Humanoid or HumanoidRootPart"
	end
	pcall(function()
		cHum.DisplayDistanceType = Enum.HumanoidDisplayDistanceType.None
		cHum.HealthDisplayType = Enum.HumanoidHealthDisplayType.AlwaysOff
		cHum.EvaluateStateMachine = false
	end)
	for _, d in ipairs(model:GetDescendants()) do prepareClonePart(d) end
	cRoot.Anchored = true
	cRoot.CFrame = rootR.CFrame
	model.Parent = workspace.CurrentCamera

	local okA, errA = pcall(function() cHum:ApplyDescriptionReset(desc) end)
	if not okA then okA, errA = pcall(function() cHum:ApplyDescription(desc) end) end
	if not okA then
		model:Destroy()
		return false, "ApplyDescription on the copy failed (" .. tostring(errA) .. ")"
	end
	for _, d in ipairs(model:GetDescendants()) do prepareClonePart(d) end
	local partConn = model.DescendantAdded:Connect(prepareClonePart)
	cRoot = model:FindFirstChild("HumanoidRootPart") or cRoot
	cRoot.Anchored = true

	local hidden = {}
	local function addHidden(d)
		if d:IsA("BasePart") and d.Name ~= "HumanoidRootPart" and not d:FindFirstAncestorOfClass("Tool") then
			hidden[#hidden + 1] = d
		end
	end
	for _, d in ipairs(char:GetDescendants()) do addHidden(d) end
	local hideConn = char.DescendantAdded:Connect(addHidden)

	local realMotors, cloneMotors, lastMap = collectMotors(char), collectMotors(model), os.clock()
	Spoof.clone = { model = model, hidden = hidden, conn = {
		Disconnect = function() partConn:Disconnect() hideConn:Disconnect() end,
	} }

	RunService:BindToRenderStep("OnyxSpoofClone", Enum.RenderPriority.Camera.Value + 1, function()
		if unloaded or Spoof.clone == nil or not char.Parent or not model.Parent then return end
		local rr = char:FindFirstChild("HumanoidRootPart")
		if not rr then return end
		if os.clock() - lastMap > 1 then
			realMotors, cloneMotors, lastMap = collectMotors(char), collectMotors(model), os.clock()
		end
		-- keep the feet on the ground even when the target is taller or shorter than you
		local off = (cHum.HipHeight + cRoot.Size.Y / 2) - (hum.HipHeight + rr.Size.Y / 2)
		cRoot.CFrame = rr.CFrame * CFrame.new(0, off, 0)
		for k, rm in pairs(realMotors) do
			local cm = cloneMotors[k]
			if cm and rm.Parent and cm.Parent then cm.Transform = rm.Transform end
		end
		for _, p in ipairs(hidden) do
			if p.Parent then p.LocalTransparencyModifier = 1 end
		end
	end)
	return true
end

local function applyAvatar(char)
	local hum = char:WaitForChild("Humanoid", 5)
	if not hum or not Spoof.desc then return false, "no humanoid found" end
	if not Spoof.originalDesc then
		pcall(function() Spoof.originalDesc = hum:GetAppliedDescription() end)
	end
	Spoof.avatarNote = nil
	if Settings.SpoofClone then
		local okClone, errClone = startClone(char, hum, Spoof.desc)
		if okClone then
			Spoof.avatarChanged, Spoof.avatarMethod = true, "full body clone"
			return true
		end
		Spoof.avatarNote = "full body clone failed: " .. tostring(errClone)
	end
	local method = "HumanoidDescription"
	local ok, err = applyDescription(hum, Spoof.desc)
	if ok then
		task.wait(0.6)
		if descriptionMatches(hum, Spoof.desc) == false then
			ok, err = false, "ApplyDescription ran but the appearance did not change (reverted by the game or client)"
		end
	end
	if not ok then
		local fbOk, fbErr = applyAppearanceFallback(char, hum, Spoof.userId)
		if fbOk then
			Spoof.avatarNote = (Spoof.avatarNote and (Spoof.avatarNote .. "; ") or "")
				.. "HumanoidDescription on your real character: " .. tostring(err)
			ok, err, method = true, nil, "appearance copy (clothes and accessories only)"
		else
			err = tostring(err) .. " | fallback: " .. tostring(fbErr)
		end
	end
	if ok then
		Spoof.avatarChanged = true
		Spoof.avatarMethod = method
		-- a new body can replace the arm parts: put the steal hitbox on the new ones
		task.delay(1.5, function()
			if not unloaded and Settings.StealHitbox then applyHitbox(player.Character) end
		end)
	end
	return ok, err
end

local function applyName(char)
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if not hum or not Spoof.shownName then return end
	if Spoof.realHumDisplay == nil then Spoof.realHumDisplay = hum.DisplayName end
	if hum.DisplayName ~= Spoof.shownName then hum.DisplayName = Spoof.shownName end
end

local function isWordChar(c)
	return c ~= "" and c:find("[%w_]") ~= nil
end

-- Replaces `from` with `to` only where `from` is a whole word (so "Bob" does not hit "Bobby").
local function replaceWord(text, from, to)
	if from == "" or from == to then return text end
	local out, pos = {}, 1
	while true do
		local s, e = text:find(from, pos, true)
		if not s then break end
		local before = s > 1 and text:sub(s - 1, s - 1) or ""
		local after = text:sub(e + 1, e + 1)
		if isWordChar(before) or isWordChar(after) then
			out[#out + 1] = text:sub(pos, e)
		else
			out[#out + 1] = text:sub(pos, s - 1) .. to
		end
		pos = e + 1
	end
	out[#out + 1] = text:sub(pos)
	return table.concat(out)
end

local function rewriteText(text)
	local t = replaceWord(text, "@" .. Spoof.realName, "@" .. Spoof.username)
	t = replaceWord(t, Spoof.realDisplay, Spoof.shownName)
	t = replaceWord(t, Spoof.realName, Spoof.username)
	return t
end

local function processInstance(d)
	if not Spoof.active or unloaded then return end
	if d:IsA("TextLabel") or d:IsA("TextButton") then
		if not Settings.SpoofName or not Spoof.shownName then return end
		local text = d.Text
		if text == "" or Spoof.produced[d] == text then return end
		local newText = rewriteText(text)
		if newText ~= text and not isOurs(d) then
			Spoof.labels[d] = text
			Spoof.produced[d] = newText
			Spoof.textCount = Spoof.textCount + 1
			d.Text = newText
		end
	elseif d:IsA("ImageLabel") or d:IsA("ImageButton") then
		if not Settings.SpoofAvatar or not Spoof.newStr then return end
		local img = d.Image
		if img == "" or Spoof.produced[d] == img or not img:find(Spoof.realStr, 1, true) then return end
		local newImg = img:gsub("%f[%d]" .. Spoof.realStr .. "%f[%D]", Spoof.newStr)
		if newImg ~= img and not isOurs(d) then
			Spoof.images[d] = img
			Spoof.produced[d] = newImg
			Spoof.imageCount = Spoof.imageCount + 1
			d.Image = newImg
		end
	end
end

-- Full pass over your character, the game's GUI and Roblox's own menus. Yields every few hundred objects.
local function scanNow(includeWorkspace)
	if not Spoof.active or Spoof.scanning then return end
	Spoof.scanning = true
	pcall(function()
		local roots = {}
		if player.Character then roots[#roots + 1] = player.Character end
		local pg = player:FindFirstChild("PlayerGui")
		if pg then roots[#roots + 1] = pg end
		local cg = getCoreGui()
		if cg then roots[#roots + 1] = cg end
		if includeWorkspace then roots[#roots + 1] = workspace end -- name tags the game keeps in the world
		for _, root in ipairs(roots) do
			local ok, list = pcall(function() return root:GetDescendants() end)
			if ok then
				for i, d in ipairs(list) do
					if not Spoof.active or unloaded then return end
					pcall(processInstance, d)
					if i % 400 == 0 then task.wait() end
				end
			end
		end
	end)
	Spoof.scanning = false
end

local function scanTexts()
	if Spoof.active and not Spoof.scanning then task.spawn(scanNow) end
end

-- Objects created after the spoof starts (player list rows, chat lines, name tags) are rewritten as they appear
-- and again whenever their text/image changes. The per-object connections end when the object is destroyed.
local function watchRoot(root)
	if not root or Spoof.watched[root] then return end
	Spoof.watched[root] = true
	track(root.DescendantAdded:Connect(function(d)
		if not Spoof.active then return end
		if d:IsA("TextLabel") or d:IsA("TextButton") then
			d:GetPropertyChangedSignal("Text"):Connect(function() pcall(processInstance, d) end)
		elseif d:IsA("ImageLabel") or d:IsA("ImageButton") then
			d:GetPropertyChangedSignal("Image"):Connect(function() pcall(processInstance, d) end)
		else
			return
		end
		task.defer(function() pcall(processInstance, d) end)
	end))
end

local function restoreText()
	for label, original in pairs(Spoof.labels) do
		if label.Parent then label.Text = original end
	end
	table.clear(Spoof.labels)
	for img, original in pairs(Spoof.images) do
		if img.Parent then img.Image = original end
	end
	table.clear(Spoof.images)
	table.clear(Spoof.produced)
end

local function applyAll(char)
	local avatarOk, avatarErr = true, nil
	watchRoot(getCoreGui())
	watchRoot(player:FindFirstChild("PlayerGui"))
	watchRoot(char)
	if Settings.SpoofName then watchRoot(workspace) end
	if Settings.SpoofAvatar and Spoof.desc then avatarOk, avatarErr = applyAvatar(char) end
	if Settings.SpoofName then applyName(char) end
	scanNow(true)
	return avatarOk, avatarErr
end

-- Puts your own avatar back (used by Restore and when an Apply turns the avatar part off).
local function revertAvatar()
	local method = Spoof.avatarMethod
	stopClone()
	local changed, original, realId = Spoof.avatarChanged, Spoof.originalDesc, Spoof.realId
	Spoof.originalDesc, Spoof.avatarChanged, Spoof.avatarMethod, Spoof.avatarNote = nil, false, nil, nil
	if method == "full body clone" then return end -- your real character was never changed
	local char = player.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if not changed or not hum then return end
	task.spawn(function()
		local ok = false
		if original then ok = applyDescription(hum, original) end
		if not ok then
			local okD, d = pcall(function() return Players:GetHumanoidDescriptionFromUserId(realId) end)
			if okD and d and hum.Parent then ok = applyDescription(hum, d) end
		end
		if not ok and hum.Parent then applyAppearanceFallback(char, hum, realId) end
		task.delay(1.5, function()
			if not unloaded and Settings.StealHitbox then applyHitbox(player.Character) end
		end)
	end)
end

local function revertName()
	local hum = player.Character and player.Character:FindFirstChildOfClass("Humanoid")
	if hum and Spoof.realHumDisplay then hum.DisplayName = Spoof.realHumDisplay end
	Spoof.realHumDisplay = nil
end

local function restoreSpoof()
	local wasActive = Spoof.active
	Spoof.active = false
	restoreText()
	revertName()
	revertAvatar()
	Spoof.userId, Spoof.username, Spoof.shownName, Spoof.desc, Spoof.newStr = nil, nil, nil, nil, nil
	return wasActive
end
restoreSpoofFn = restoreSpoof

-- Applies a name change, an avatar change, or both, depending on the Spoof Avatar / Spoof Name toggles.
--   avatar needs a user ID; name needs a custom name, a user ID, or both (custom name wins for the shown name).
-- Looks up the user (id -> name, display name, avatar). Yields, so call it from a task.
local function startSpoofInner(rawId, customName)
	local wantAvatar, wantName = Settings.SpoofAvatar, Settings.SpoofName
	if not wantAvatar and not wantName then
		return false, "Turn on Spoof Avatar and/or Spoof Name first."
	end
	local custom = sanitizeCustomName(customName)
	local idText = tostring(rawId or "")
	local id = idText ~= "" and tonumber(idText) or nil
	if idText ~= "" and (not id or id < 1 or id ~= math.floor(id) or id > 1e13) then
		return false, "Enter a numeric Roblox user ID (digits only)."
	end
	if wantAvatar and not id then
		return false, "Spoof Avatar needs a Roblox user ID. For a name-only change, turn Spoof Avatar off."
	end
	if wantName and not id and not custom then
		return false, "Spoof Name needs a Custom Name or a Roblox user ID."
	end

	local username, display
	if id then
		local okName, res = pcall(function() return Players:GetNameFromUserIdAsync(id) end)
		if not okName or type(res) ~= "string" or res == "" then
			return false, "No Roblox user found for that ID (" .. tostring(res) .. ")."
		end
		username, display = res, res
		pcall(function()
			local infos = game:GetService("UserService"):GetUserInfosByUserIdsAsync({ id })
			if infos and infos[1] and type(infos[1].DisplayName) == "string" and infos[1].DisplayName ~= "" then
				display = infos[1].DisplayName
			end
		end)
	else
		username = custom:gsub("%s", "")
		if username == "" then username = custom end
		display = custom
	end

	local desc
	if wantAvatar then
		local okD, res = pcall(function() return Players:GetHumanoidDescriptionFromUserId(id) end)
		if okD and res then
			desc = res
		else
			warn("[Onyx] GetHumanoidDescriptionFromUserId failed:", res) -- not fatal: the appearance copy only needs the id
			Spoof.descErr = tostring(res)
		end
	end
	if unloaded then return false, "Script was unloaded." end

	Spoof.active = false -- stop live rewriting while the old target is put back
	restoreText()
	if not wantName then revertName() end
	if not wantAvatar and Spoof.avatarChanged then revertAvatar() end
	Spoof.userId = id and math.floor(id) or nil
	Spoof.newStr = Spoof.userId and string.format("%d", Spoof.userId) or nil
	Spoof.username = wantName and username or nil
	Spoof.shownName = wantName and (custom or display) or nil
	Spoof.desc = desc
	Spoof.avatarNote = (wantAvatar and not desc) and ("HumanoidDescription lookup failed: " .. tostring(Spoof.descErr)) or nil
	Spoof.textCount, Spoof.imageCount = 0, 0
	Spoof.active = true

	local char = player.Character
	local avatarOk, avatarErr = true, nil
	if char then
		if wantAvatar and not Spoof.desc then
			-- no description: go straight to the appearance copy
			local hum = char:WaitForChild("Humanoid", 5)
			if hum then
				if not Spoof.originalDesc then pcall(function() Spoof.originalDesc = hum:GetAppliedDescription() end) end
				avatarOk, avatarErr = applyAppearanceFallback(char, hum, Spoof.userId)
				if avatarOk then Spoof.avatarChanged, Spoof.avatarMethod = true, "appearance copy (clothes and accessories only)" end
			else
				avatarOk, avatarErr = false, "no humanoid found"
			end
			if wantName then applyName(char) end
			watchRoot(getCoreGui()); watchRoot(player:FindFirstChild("PlayerGui")); watchRoot(char)
			if wantName then watchRoot(workspace) end
			scanNow(true)
		else
			avatarOk, avatarErr = applyAll(char)
		end
	end

	local parts = {}
	if wantName then
		parts[#parts + 1] = "name " .. Spoof.shownName .. (id and (" (@" .. username .. ")") or "")
	end
	if wantAvatar then
		parts[#parts + 1] = "avatar of @" .. username
	end
	local stats = {}
	if wantName then
		stats[#stats + 1] = string.format("%d texts", Spoof.textCount)
	end
	if wantAvatar then
		stats[#stats + 1] = string.format("%d images", Spoof.imageCount)
	end
	local info = " Rewrote " .. table.concat(stats, " and ") .. " on screen."
	if wantName and Spoof.textCount == 0 then
		info = info .. " (No text matched yet; open the player list or People page and it updates as it loads.)"
	end
	if wantAvatar and not avatarOk then
		return true, "Applied " .. (wantName and ("name " .. Spoof.shownName) or "nothing else")
			.. ", but the avatar could not be applied: " .. tostring(avatarErr) .. info
	end
	local how = (wantAvatar and Spoof.avatarMethod) and (" Avatar via " .. Spoof.avatarMethod .. ".") or ""
	if wantAvatar and Spoof.avatarNote then how = how .. " Note: " .. Spoof.avatarNote .. "." end
	return true, "Now showing " .. table.concat(parts, " + ") .. ". Only you can see this." .. how .. info
end

-- busy is always released, even if something inside throws
local function startSpoof(rawId, customName)
	if Spoof.busy then return false, "Still working on the last request, wait a moment." end
	Spoof.busy = true
	local ok, a, b = pcall(startSpoofInner, rawId, customName)
	Spoof.busy = false
	if not ok then return false, "Spoof error: " .. tostring(a) end
	return a, b
end

track(player.CharacterRemoving:Connect(function()
	if Spoof.clone then stopClone() end
end))

track(player.CharacterAdded:Connect(function(char)
	if not Spoof.active or not Settings.SpoofReapply then return end
	task.wait(1.5) -- let the game finish building the character first
	if Spoof.active and not unloaded and char.Parent then
		local ok, err = pcall(applyAll, char)
		if not ok then warn("[Onyx] spoof reapply failed:", err) end
	end
end))

local lastSpoofScan = 0
local function spoofStep()
	if not Spoof.active then return end
	local now = os.clock()
	if now - lastSpoofScan < 1.2 then return end
	lastSpoofScan = now
	if Settings.SpoofName then applyName(player.Character) end -- the game may reset it
	scanTexts()
end

playIntro()

--// Key system: shown after the intro. The first time you enter the key it is remembered (OnyxBL/key.txt), so
-- later loads only show "Checking key..." then "Key is valid" and continue. Blocks until the key is accepted
-- or the script is unloaded. The key is stored in this file, so it keeps casual users out but is not real protection.
local KEY = "ONYXTHEBEST1.3"
local KEY_FILE = ROOT_DIR .. "/key.txt"
local keyFsOk = type(isfile) == "function" and type(readfile) == "function" and type(writefile) == "function"
	and type(isfolder) == "function" and type(makefolder) == "function"

local function keyMatches(typed)
	typed = tostring(typed or ""):gsub("^%s+", ""):gsub("%s+$", "")
	return typed:upper() == KEY:upper()
end

local function hasSavedKey()
	if not keyFsOk then return false end
	local ok, valid = pcall(function() return isfile(KEY_FILE) and keyMatches(readfile(KEY_FILE)) end)
	return ok and valid == true
end

local function saveKey()
	if not keyFsOk then return end
	pcall(function()
		if not isfolder(ROOT_DIR) then makefolder(ROOT_DIR) end
		writefile(KEY_FILE, KEY)
	end)
end

local function runKeyGate()
	keyGui = makeGui("OnyxKey")
	keyGui.DisplayOrder = 10001
	local gui = keyGui
	local okColor, badColor = Color3.fromRGB(120, 230, 160), Color3.fromRGB(255, 110, 130)
	local saved = hasSavedKey()
	local cardH = saved and 170 or 310

	local backdrop = new("Frame", {
		Size = UDim2.fromScale(1, 1), BackgroundColor3 = Color3.new(0, 0, 0),
		BackgroundTransparency = 1, BorderSizePixel = 0,
	}, gui)

	-- holder fades as one piece; the card inside keeps its glowing outline unclipped
	local holder = new("CanvasGroup", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(410, cardH + 30), BackgroundTransparency = 1, GroupTransparency = 1,
	}, gui)
	local vp = workspace.CurrentCamera and workspace.CurrentCamera.ViewportSize or Vector2.new(800, 600)
	local baseScale = math.clamp(math.min(vp.X / 440, vp.Y / (cardH + 60)), 0.55, 1)
	local scale = new("UIScale", { Scale = baseScale * 0.9 }, holder)

	local card = new("Frame", {
		AnchorPoint = Vector2.new(0.5, 0.5), Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(380, cardH), BackgroundColor3 = WHITE, BorderSizePixel = 0,
	}, holder)
	corner(card, 18)
	gradient(card, Theme.Bg1, Theme.Bg2, 115)
	outline(card, Theme.Accent, 1.5, 0.1)

	local function text(props, parent)
		props.BackgroundTransparency = 1
		props.TextXAlignment = props.TextXAlignment or Enum.TextXAlignment.Center
		return new("TextLabel", props, parent or card)
	end

	text({
		Position = UDim2.new(0, 0, 0, 16), Size = UDim2.new(1, 0, 0, 34), Text = "ONYX",
		Font = Enum.Font.GothamBlack, TextSize = 30, TextColor3 = Theme.Silver,
	})
	text({
		Position = UDim2.new(0, 0, 0, 50), Size = UDim2.new(1, 0, 0, 16), Text = "KEY SYSTEM",
		Font = Enum.Font.GothamBold, TextSize = 12, TextColor3 = Theme.AccentSoft,
	})
	local status = text({
		Position = saved and UDim2.new(0, 20, 0, 98) or UDim2.new(0, 20, 0, 176),
		Size = UDim2.new(1, -40, 0, saved and 36 or 18), Text = "",
		Font = saved and Enum.Font.GothamBold or Enum.Font.GothamMedium, TextSize = saved and 18 or 13,
		TextColor3 = Theme.Text,
	})

	local valid, busy = false, false

	-- "Checking key..." for a moment, then the verdict. Returns the verdict.
	local function runCheck(isOk)
		status.TextColor3 = Theme.Text
		local started, step = os.clock(), 0
		while os.clock() - started < 0.9 and not unloaded do
			step = step + 1
			status.Text = "Checking key" .. string.rep(".", (step - 1) % 3 + 1)
			task.wait(0.25)
		end
		if isOk then
			status.Text, status.TextColor3 = "Key is valid", okColor
			playSfx("success")
		else
			status.Text, status.TextColor3 = "Invalid key. Get one from the Onyx Discord.", badColor
			playSfx("error")
		end
		return isOk
	end

	if not saved then
		text({
			Position = UDim2.new(0, 20, 0, 76), Size = UDim2.new(1, -40, 0, 22),
			Text = "Get a free key from the Onyx Discord",
			Font = Enum.Font.GothamMedium, TextSize = 15, TextColor3 = Theme.Text,
		})

		-- the link is a text box so it can still be selected and copied by hand if the executor has no clipboard
		new("TextBox", {
			Position = UDim2.new(0, 20, 0, 100), Size = UDim2.new(1, -40, 0, 22), BackgroundTransparency = 1,
			Text = DISCORD_INVITE, ClearTextOnFocus = false, Font = Enum.Font.Gotham, TextSize = 13,
			TextColor3 = Theme.AccentSoft,
		}, card)

		local input = new("TextBox", {
			Position = UDim2.new(0, 20, 0, 130), Size = UDim2.new(1, -40, 0, 42), BackgroundColor3 = Theme.Bg2,
			Text = "", PlaceholderText = "Enter your key", PlaceholderColor3 = Theme.Silver, ClearTextOnFocus = false,
			Font = Enum.Font.GothamMedium, TextSize = 15, TextColor3 = Theme.Text,
		}, card)
		corner(input, 10)
		local inputEdge = outline(input, Theme.Stroke, 1, 0.5)
		input.Focused:Connect(function() tween(inputEdge, TI_FAST, { Transparency = 0, Color = Theme.AccentSoft }) end)
		input.FocusLost:Connect(function() tween(inputEdge, TI_FAST, { Transparency = 0.5, Color = Theme.Stroke }) end)

		-- the gradient also tints a button's own text, so the label is a separate child on top
		local enterBtn = new("TextButton", {
			Position = UDim2.new(0, 20, 0, 200), Size = UDim2.new(1, -40, 0, 42), Text = "",
			AutoButtonColor = false, BackgroundColor3 = WHITE,
		}, card)
		corner(enterBtn, 10)
		gradient(enterBtn, Theme.Accent, Theme.AccentDark, 0)
		new("TextLabel", {
			Size = UDim2.fromScale(1, 1), BackgroundTransparency = 1, Text = "Enter", Font = Enum.Font.GothamBold,
			TextSize = 16, TextColor3 = WHITE, ZIndex = 3,
		}, enterBtn)
		enterBtn.MouseEnter:Connect(function() tween(enterBtn, TI_FAST, { BackgroundColor3 = Color3.fromRGB(236, 220, 255) }) end)
		enterBtn.MouseLeave:Connect(function() tween(enterBtn, TI_FAST, { BackgroundColor3 = WHITE }) end)

		local copyBtn = new("TextButton", {
			Position = UDim2.new(0, 20, 0, 252), Size = UDim2.new(1, -40, 0, 36), Text = "Copy Discord Link",
			Font = Enum.Font.GothamMedium, TextSize = 14, TextColor3 = Theme.Text, AutoButtonColor = false,
			BackgroundColor3 = Theme.Element, BackgroundTransparency = 0.35,
		}, card)
		corner(copyBtn, 10)
		outline(copyBtn, Theme.Stroke, 1, 0.5)
		copyBtn.MouseEnter:Connect(function() tween(copyBtn, TI_FAST, { BackgroundTransparency = 0.1 }) end)
		copyBtn.MouseLeave:Connect(function() tween(copyBtn, TI_FAST, { BackgroundTransparency = 0.35 }) end)

		local function shake()
			local base = input.Position
			for _, dx in ipairs({ 8, -8, 5, -5, 0 }) do
				tween(input, TweenInfo.new(0.05), { Position = base + UDim2.fromOffset(dx, 0) })
				task.wait(0.05)
			end
		end

		local function submit()
			if valid or busy then return end
			busy = true
			input.TextEditable = false
			if runCheck(keyMatches(input.Text)) then
				saveKey()
				valid = true
			else
				task.spawn(shake)
				input.TextEditable = true
				busy = false
			end
		end

		enterBtn.Activated:Connect(function()
			playSfx("click")
			task.spawn(submit)
		end)
		input.FocusLost:Connect(function(enterPressed)
			if enterPressed then task.spawn(submit) end
		end)
		copyBtn.Activated:Connect(function()
			playSfx("click")
			if copyText(DISCORD_INVITE) then
				copyBtn.Text = "Copied!"
			else
				copyBtn.Text = "Copy not supported, copy the link above"
			end
			task.delay(2, function()
				if copyBtn.Parent then copyBtn.Text = "Copy Discord Link" end
			end)
		end)
	end

	-- entrance
	tween(backdrop, TI_MED, { BackgroundTransparency = 0.3 })
	tween(holder, TI_MED, { GroupTransparency = 0 })
	tween(scale, TI_POP, { Scale = baseScale })

	if saved then
		task.wait(0.35)
		valid = runCheck(true)
	end
	while not valid and not unloaded do task.wait() end
	if unloaded then
		if gui.Parent then gui:Destroy() end
		return false
	end

	task.wait(0.8) -- let "Key is valid" be read
	local out = TweenInfo.new(0.4, Enum.EasingStyle.Quad, Enum.EasingDirection.In)
	tween(holder, out, { GroupTransparency = 1 })
	tween(scale, out, { Scale = baseScale * 0.92 })
	tween(backdrop, out, { BackgroundTransparency = 1 })
	task.wait(0.45)
	gui:Destroy()
	if keyGui == gui then keyGui = nil end
	return true
end

if not runKeyGate() then return end

--// UI
OnyxUI = createUI()

local Window = OnyxUI:CreateWindow({
	Name = "Onyx",
	Version = "BETA 1.3",
	Subtitle = "Basketball Legends",
})

-- Shooting tab
local ShootTab = Window:CreateTab("Shooting", "target")

ShootTab:CreateSection("Perfect Shot")

ShootTab:CreateToggle({
	Name = "Perfect Shot",
	CurrentValue = Settings.PerfectShot,
	Flag = "PerfectShot",
	Callback = function(v) Settings.PerfectShot = v end,
})

ShootTab:CreateKeybind({
	Name = "Shoot Key",
	CurrentKeybind = "E",
	HoldToInteract = false,
	Flag = "ShootKey",
	Callback = function() end, -- the key is read by the raw input listener below
})

ShootTab:CreateSlider({
	Name = "Bar Fill Time",
	Range = { 0.001, 0.5 },
	Increment = 0.001,
	Suffix = "s",
	CurrentValue = Settings.TweenTime,
	Flag = "TweenTime",
	Callback = function(v) Settings.TweenTime = v end,
})

ShootTab:CreateToggle({
	Name = "Mobile Tap Shoot",
	CurrentValue = Settings.MobileTap,
	Flag = "MobileTap",
	Callback = function(v) Settings.MobileTap = v end,
})

ShootTab:CreateToggle({
	Name = "Spoof Bar Reads (executor)",
	CurrentValue = Settings.SpoofReads,
	Flag = "SpoofReads",
	Callback = function(v)
		Settings.SpoofReads = v
		if v and not installSpoof() then
			OnyxUI:Notify({
				Title = "Spoof unavailable",
				Content = "This executor lacks hookmetamethod/checkcaller, so bar reads can't be spoofed.",
				Duration = 6,
			})
		end
	end,
})

ShootTab:CreateSlider({
	Name = "Pin Duration",
	Range = { 0, 2 },
	Increment = 0.05,
	Suffix = "s",
	CurrentValue = Settings.PinTime,
	Flag = "PinTime",
	Callback = function(v) Settings.PinTime = v end,
})

ShootTab:CreateToggle({
	Name = "Require Ball Check",
	CurrentValue = Settings.RequireBall,
	Flag = "RequireBall",
	Callback = function(v) Settings.RequireBall = v end,
})

ShootTab:CreateToggle({
	Name = "Hold Bar Full (fallback)",
	CurrentValue = Settings.HoldBarFull,
	Flag = "HoldBarFull",
	Callback = function(v) Settings.HoldBarFull = v end,
})

ShootTab:CreateButton({
	Name = "Run Diagnostics (see F9 console)",
	Callback = function()
		diagnose()
		OnyxUI:Notify({
			Title = "Diagnostics",
			Content = "Results printed to the developer console (F9).",
			Duration = 5,
		})
	end,
})

-- Steal tab
local StealTab = Window:CreateTab("Steal", "hand")

StealTab:CreateSection("Arm Hitbox")

StealTab:CreateToggle({
	Name = "Steal Hitbox",
	CurrentValue = Settings.StealHitbox,
	Flag = "StealHitbox",
	Callback = function(v)
		Settings.StealHitbox = v
		if v then applyHitbox(player.Character) else restoreHitbox() end
	end,
})

StealTab:CreateSlider({
	Name = "Reach Size",
	Range = { 1, 20 },
	Increment = 1,
	Suffix = "studs",
	CurrentValue = Settings.ReachSize,
	Flag = "ReachSize",
	Callback = function(v)
		Settings.ReachSize = v
		applyHitbox(player.Character)
	end,
})

StealTab:CreateSlider({
	Name = "Arm Transparency",
	Range = { 0, 1 },
	Increment = 0.05,
	CurrentValue = Settings.ArmTransparency,
	Flag = "ArmTransparency",
	Callback = function(v)
		Settings.ArmTransparency = v
		applyHitbox(player.Character)
	end,
})

StealTab:CreateColorPicker({
	Name = "Arm Color",
	Color = Settings.ArmColor,
	Flag = "ArmColor",
	Callback = function(c)
		Settings.ArmColor = c
		applyHitbox(player.Character)
	end,
})

-- Movement tab
local MoveTab = Window:CreateTab("Movement", "zap")

MoveTab:CreateSection("Speed Glide")

local GlideToggle = MoveTab:CreateToggle({
	Name = "Speed Glide",
	CurrentValue = Settings.Glide,
	Flag = "Glide",
	Callback = function(v) Settings.Glide = v end,
})

MoveTab:CreateSlider({
	Name = "Glide Speed",
	Range = { 1, 80 },
	Increment = 1,
	Suffix = "studs/s",
	CurrentValue = Settings.GlideSpeed,
	Flag = "GlideSpeed",
	Callback = function(v) Settings.GlideSpeed = v end,
})

MoveTab:CreateKeybind({
	Name = "Toggle Glide Key",
	CurrentKeybind = "H",
	HoldToInteract = false,
	Flag = "GlideKey",
	Callback = function() GlideToggle:Set(not Settings.Glide) end,
})

-- Defense tab
local DefTab = Window:CreateTab("Defense", "shield")

DefTab:CreateSection("Auto Guard")

DefTab:CreateToggle({
	Name = "Auto Guard",
	CurrentValue = Settings.AutoGuard,
	Flag = "AutoGuard",
	Callback = function(v) Settings.AutoGuard = v end,
})

DefTab:CreateKeybind({
	Name = "Guard Key",
	CurrentKeybind = "G",
	HoldToInteract = false,
	Flag = "GuardKey",
	Callback = function() end, -- read by the raw input listener
})

DefTab:CreateToggle({
	Name = "Auto Hold Guard Key",
	CurrentValue = Settings.AutoHoldKey,
	Flag = "AutoHoldKey",
	Callback = function(v) Settings.AutoHoldKey = v end,
})

DefTab:CreateToggle({
	Name = "Face Target",
	CurrentValue = Settings.FaceTarget,
	Flag = "FaceTarget",
	Callback = function(v) Settings.FaceTarget = v end,
})

DefTab:CreateToggle({
	Name = "Follow Target",
	CurrentValue = Settings.FollowTarget,
	Flag = "FollowTarget",
	Callback = function(v) Settings.FollowTarget = v end,
})

DefTab:CreateToggle({
	Name = "Ignore Teammates",
	CurrentValue = Settings.IgnoreTeammates,
	Flag = "IgnoreTeammates",
	Callback = function(v) Settings.IgnoreTeammates = v end,
})

DefTab:CreateSlider({
	Name = "Guard Range",
	Range = { 5, 60 },
	Increment = 1,
	Suffix = "studs",
	CurrentValue = Settings.GuardRange,
	Flag = "GuardRange",
	Callback = function(v) Settings.GuardRange = v end,
})

DefTab:CreateSlider({
	Name = "Follow Speed",
	Range = { 1, 40 },
	Increment = 1,
	Suffix = "studs/s",
	CurrentValue = Settings.FollowSpeed,
	Flag = "FollowSpeed",
	Callback = function(v) Settings.FollowSpeed = v end,
})

DefTab:CreateSlider({
	Name = "Follow Distance",
	Range = { 2, 10 },
	Increment = 1,
	Suffix = "studs",
	CurrentValue = Settings.FollowDistance,
	Flag = "FollowDistance",
	Callback = function(v) Settings.FollowDistance = v end,
})

DefTab:CreateSlider({
	Name = "Guard Touch Y (phone)",
	Range = { -150, 150 },
	Increment = 1,
	Suffix = "px",
	CurrentValue = Settings.GuardTouchY,
	Flag = "GuardTouchY",
	Callback = function(v) Settings.GuardTouchY = v end,
})

DefTab:CreateSlider({
	Name = "Turn Speed",
	Range = { 4, 30 },
	Increment = 1,
	CurrentValue = Settings.GuardTurnRate,
	Flag = "GuardTurnRate",
	Callback = function(v) Settings.GuardTurnRate = v end,
})

-- Spoof tab
local SpoofTab = Window:CreateTab("Spoof", "user")

SpoofTab:CreateSection("Avatar & Name")

local spoofInfo = SpoofTab:CreateParagraph({
	Title = "Status",
	Content = "Not spoofing. Avatar needs a user ID. Name needs a custom name, a user ID, or both. Use the two toggles below to change only the name or only the avatar, then press Apply Spoof.",
})
local spoofIdInput = SpoofTab:CreateInput({
	Name = "Roblox User ID",
	Placeholder = "digits only (needed for avatar)",
	Callback = function(text) end,
})
local spoofNameInput = SpoofTab:CreateInput({
	Name = "Custom Name",
	Placeholder = "empty = the ID's name",
})

SpoofTab:CreateToggle({
	Name = "Spoof Avatar",
	CurrentValue = Settings.SpoofAvatar,
	Flag = "SpoofAvatar",
	Callback = function(v) Settings.SpoofAvatar = v end,
})

SpoofTab:CreateToggle({
	Name = "Full Body Clone",
	CurrentValue = Settings.SpoofClone,
	Flag = "SpoofClone",
	Callback = function(v) Settings.SpoofClone = v end,
})

SpoofTab:CreateToggle({
	Name = "Spoof Name",
	CurrentValue = Settings.SpoofName,
	Flag = "SpoofName",
	Callback = function(v) Settings.SpoofName = v end,
})

SpoofTab:CreateToggle({
	Name = "Reapply After Respawn",
	CurrentValue = Settings.SpoofReapply,
	Flag = "SpoofReapply",
	Callback = function(v) Settings.SpoofReapply = v end,
})

SpoofTab:CreateButton({
	Name = "Apply Spoof",
	Callback = function()
		local digits = (spoofIdInput:Get() or ""):gsub("%D", "")
		spoofIdInput:Set(digits)
		spoofInfo:SetContent(digits ~= "" and ("Looking up user " .. digits .. "...") or "Applying...")
		local ok, msg = startSpoof(digits, spoofNameInput:Get())
		spoofInfo:SetContent(msg)
		notify(ok and "Spoof applied" or "Spoof failed", msg, 6)
	end,
})

SpoofTab:CreateButton({
	Name = "Restore Original",
	Callback = function()
		local was = restoreSpoof()
		spoofInfo:SetContent(was and "Restored your own avatar and name." or "Not spoofing.")
		notify("Spoof", was and "Restored your own avatar and name." or "Nothing to restore.", 4)
	end,
})

SpoofTab:CreateParagraph({
	Title = "Good to know",
	Content = "Local only: other players still see your real avatar and name. Name-only: turn Spoof Avatar off. Avatar-only: turn Spoof Name off. Full Body Clone copies the whole body (head, limbs, size), not just clothes. Pressing Apply again with different toggles updates what is shown and puts back what you turned off.",
})

-- Discord tab
local DiscordTab = Window:CreateTab("Discord")

DiscordTab:CreateSection("Onyx Server")

DiscordTab:CreateParagraph({
	Title = "Join the Onyx Discord",
	Content = DISCORD_INVITE,
})

DiscordTab:CreateButton({
	Name = "Copy Invite Link",
	Callback = function()
		if copyText(DISCORD_INVITE) then
			notify("Copied", "Invite link copied. Paste it into your browser or Discord.", 5)
		else
			showLinkBox()
			notify("Copy not supported", "Your executor can't copy. Use the link box to copy it by hand.", 6)
		end
	end,
})

DiscordTab:CreateButton({
	Name = "Show Link Box (copy by hand)",
	Callback = showLinkBox,
})

-- Settings tab
local MiscTab = Window:CreateTab("Settings", "settings")

MiscTab:CreateSection("Interface")

MiscTab:CreateToggle({
	Name = "Snow Effect",
	CurrentValue = Settings.Snow,
	Flag = "Snow",
	Callback = function(v)
		Settings.Snow = v
		OnyxUI:SetSnow(v)
	end,
})

MiscTab:CreateToggle({
	Name = "Embers Effect",
	CurrentValue = Settings.Embers,
	Flag = "Embers",
	Callback = function(v) Settings.Embers = v end,
})

MiscTab:CreateToggle({
	Name = "UI Sounds",
	CurrentValue = Settings.Sounds,
	Flag = "Sounds",
	Callback = function(v) Settings.Sounds = v end,
})

MiscTab:CreateSlider({
	Name = "Sound Volume",
	Range = { 0, 1 },
	Increment = 0.05,
	CurrentValue = Settings.SoundVolume,
	Flag = "SoundVolume",
	Callback = function(v) Settings.SoundVolume = v end,
})

MiscTab:CreateSection("Configuration")

local cfgInfo = MiscTab:CreateParagraph({ Title = "Autoload", Content = "" })
local nameInput = MiscTab:CreateInput({ Name = "Config Name", Placeholder = "type a name" })
local cfgDrop
local pendingDelete, pendingDeleteAt = nil, 0

local function refreshInfo()
	local auto = readAutoload()
	local lines = {}
	if not fsOk then
		table.insert(lines, "This executor has no file functions, so configs can't be saved.")
	else
		table.insert(lines, "Autoload: " .. (auto or "none") .. ". It is applied every time the script starts.")
	end
	if reloadQueued then
		table.insert(lines, "Server switch: the script is queued to re-run, then your autoload applies.")
	else
		table.insert(lines, "Server switch: not queued. Set RELOAD_SOURCE at the top of the script, or put the script in your executor's autoexec folder.")
	end
	cfgInfo:SetContent(table.concat(lines, "\n"))
end

local function refreshList(keep)
	cfgDrop:Refresh(listConfigs(), keep)
end

local function selectedConfig()
	local sel = cfgDrop:Get()
	if not sel then
		notify("No config selected", "Open the Saved Configs list and pick one first.", 5)
		return nil
	end
	return sel
end

cfgDrop = MiscTab:CreateDropdown({
	Name = "Saved Configs",
	Options = listConfigs(),
	CurrentOption = nil,
	Callback = function(name)
		if name then nameInput:Set(name) end
	end,
})

MiscTab:CreateButton({
	Name = "Create Config (from name above)",
	Callback = function()
		local name = sanitizeName(nameInput:Get())
		if not name then
			notify("Invalid name", "Use letters, numbers, spaces, - or _ (max 32 characters).", 5)
			return
		end
		if configExists(name) then
			notify("Already exists", "'" .. name .. "' exists. Select it and use Overwrite Selected.", 6)
			return
		end
		local ok, err = writeConfig(name)
		if ok then
			nameInput:Set(name)
			refreshList(name)
			notify("Config saved", "Saved '" .. name .. "'.", 4)
		else
			notify("Save failed", err or "unknown error", 6)
		end
	end,
})

MiscTab:CreateButton({
	Name = "Load Selected",
	Callback = function()
		local sel = selectedConfig()
		if not sel then return end
		local ok, msg = loadConfig(sel)
		notify(ok and "Config loaded" or "Load failed", msg, 5)
	end,
})

MiscTab:CreateButton({
	Name = "Overwrite Selected (with current settings)",
	Callback = function()
		local sel = selectedConfig()
		if not sel then return end
		local ok, err = writeConfig(sel)
		notify(ok and "Config overwritten" or "Overwrite failed",
			ok and ("'" .. sel .. "' now holds your current settings.") or (err or "unknown error"), 5)
	end,
})

MiscTab:CreateButton({
	Name = "Delete Selected",
	Callback = function()
		local sel = selectedConfig()
		if not sel then return end
		if pendingDelete == sel and os.clock() - pendingDeleteAt < 4 then
			pendingDelete = nil
			local ok, err = pcall(delfile, cfgPath(sel))
			if not ok then
				notify("Delete failed", tostring(err), 6)
				return
			end
			if readAutoload() == sel then writeAutoload(nil) end
			nameInput:Set("")
			refreshList(nil)
			refreshInfo()
			notify("Config deleted", "'" .. sel .. "' was removed.", 4)
		else
			pendingDelete, pendingDeleteAt = sel, os.clock()
			notify("Confirm delete", "Press Delete Selected again within 4 seconds to delete '" .. sel .. "'.", 4)
		end
	end,
})

MiscTab:CreateButton({
	Name = "Set Selected As Autoload",
	Callback = function()
		local sel = selectedConfig()
		if not sel then return end
		if writeAutoload(sel) then
			refreshInfo()
			notify("Autoload set", "'" .. sel .. "' loads automatically when the script starts.", 5)
		else
			notify("Autoload failed", "Could not write the autoload file.", 5)
		end
	end,
})

MiscTab:CreateButton({
	Name = "Disable Autoload",
	Callback = function()
		if writeAutoload(nil) then
			refreshInfo()
			notify("Autoload off", "No config will load automatically.", 4)
		end
	end,
})

MiscTab:CreateButton({
	Name = "Refresh Config List",
	Callback = function()
		refreshList(cfgDrop:Get())
		refreshInfo()
	end,
})

MiscTab:CreateSection("Script")

MiscTab:CreateButton({
	Name = "Unload Script",
	Callback = unloadAll,
})

refreshInfo()

--// Start
hookMobileButtons()
buildOverlay()

-- Guard key held state (keyboard) and release of touch/mouse inputs
track(UserInputService.InputBegan:Connect(function(input)
	if input.UserInputType ~= Enum.UserInputType.Keyboard then return end
	if UserInputService:GetFocusedTextBox() then return end
	if input.KeyCode == getGuardKey() then guardKeyHeld = true end
end))

track(UserInputService.InputEnded:Connect(function(input)
	if input.UserInputType == Enum.UserInputType.Keyboard and input.KeyCode == getGuardKey() then
		guardKeyHeld = false
	end
	guardTouchInputs[input] = nil
	if input.UserInputType == Enum.UserInputType.MouseButton1 then
		for k in pairs(guardTouchInputs) do
			if k.UserInputType == Enum.UserInputType.MouseButton1 then guardTouchInputs[k] = nil end
		end
	end
end))

track(UserInputService.WindowFocusReleased:Connect(function()
	releaseGuard()
end))

-- Shoot key is read here instead of through OnyxUI's keybind callback, so a key the game
-- marks as already handled (gameProcessed) still reaches us.
local function getShootKey()
	local flag = OnyxUI.Flags and OnyxUI.Flags.ShootKey
	local name = flag and flag.CurrentKeybind or "E"
	local ok, key = pcall(function() return Enum.KeyCode[name] end)
	return ok and key or Enum.KeyCode.E
end

track(UserInputService.InputBegan:Connect(function(input)
	if input.UserInputType ~= Enum.UserInputType.Keyboard then return end
	if UserInputService:GetFocusedTextBox() then return end
	if input.KeyCode == getShootKey() then shoot() end
end))

-- Forces the bar full for PinTime seconds after a trigger, or continuously in fallback mode.
local function pinStep()
	if not Settings.PerfectShot then return end
	local holding = Settings.HoldBarFull and hasBall()
	if not holding and os.clock() >= pinUntil then return end
	local bar = findShootBar()
	if bar then bar.Size = UDim2.fromScale(1, 1) end
end

track(RunService.Heartbeat:Connect(function(dt)
	if unloaded then return end
	glideStep(dt)
	guardStep(dt)
	pinStep()
	spoofStep()
end))

track(RunService.RenderStepped:Connect(function()
	if not unloaded then pinStep() end
end))

if Settings.SpoofReads and not installSpoof() then
	OnyxUI:Notify({
		Title = "Spoof unavailable",
		Content = "This executor lacks hookmetamethod/checkcaller; using tap + pin timing only.",
		Duration = 6,
	})
end

if player.Character then task.spawn(setupCharacter, player.Character) end
track(player.CharacterAdded:Connect(setupCharacter))

if not findShootBar() then
	OnyxUI:Notify({
		Title = "Shoot bar not found",
		Content = "Perfect Shot is inactive until the shoot bar is found. Use Run Diagnostics on the Shooting tab.",
		Duration = 8,
	})
end

-- Autoload: apply the chosen config now (runs on every start, so it also covers a re-run after a server switch).
task.defer(function()
	if unloaded then return end
	local auto = readAutoload()
	if not auto then return end
	if not configExists(auto) then
		notify("Autoload missing", "Config '" .. auto .. "' no longer exists.", 6)
		return
	end
	local ok, msg = loadConfig(auto)
	if ok then
		cfgDrop:Set(auto)
		nameInput:Set(auto)
	end
	notify(ok and "Autoloaded" or "Autoload failed", msg, 5)
end)
