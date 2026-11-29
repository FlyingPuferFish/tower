-- Discord: flyingpuferfish | Roblox: UltraWinterR
--!strict

-- shotgun on the client
-- hold right mouse (or L2 / the touch button) to take the weapon out, left click (R2) to shoot
-- while aiming every other player and bot in range gets a crosshair, it turns red and grows on the one you aim at
-- a hit shows an X in the middle of the screen
-- the server decides everything important (who has the weapon, if a shot hits), this file only asks and shows
-- so even if someone changes this script, the server still checks every request

-- how it works together:
-- input (ContextActionService) -> setState -> network -> WeaponServer
-- WeaponServer -> network -> WeaponGot / ShotFx / Hit / AimPitch in this file
-- RenderStepped (only while aiming) -> list of targets -> crosshairs

-- open source packages used here:
-- Networker by leifstout - remotes, the server calls our functions by name
-- Janitor by howmanysmall - cleans up connections, guis and threads in one call
-- Spring by probablytukars (based on Quenty's Nevermore spring, MIT) - the crosshair lock on bounce

-- services
local CollectionService = game:GetService("CollectionService") -- finds bots by tag
local ContentProvider = game:GetService("ContentProvider") -- preloads the vfx
local ContextActionService = game:GetService("ContextActionService") -- mouse, gamepad and touch buttons in one place
local Debris = game:GetService("Debris") -- deletes the vfx copy after a time without a thread per shot
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService") -- per frame update of the crosshairs
local TweenService = game:GetService("TweenService") -- fades the hitmarker
local UserInputService = game:GetService("UserInputService") -- only for the window losing focus

-- modules
local Janitor = require(ReplicatedStorage.Packages.Janitor)
local Networker = require(ReplicatedStorage.Packages.Networker)
local Spring = require(ReplicatedStorage.Packages.Spring)
local AnimationModule = require(ReplicatedStorage.Modules.AnimationModule) -- plays and stops animations
local RoundConfig = require(ReplicatedStorage.GameData.RoundConfig) -- every setting and asset name
local AimTiltClient = require(script.Parent.AimTiltClient) -- upper body tilt while aiming

-- the package files don't pass their types through, so I wrote down only the parts of them this file uses
-- strict mode still checks every call this way
type JanitorObject = {
	-- adds something to clean later, methodName says how (Destroy, Disconnect, true = call/cancel it)
	-- index is an optional name, so the same thing can be removed alone later
	Add: (self: JanitorObject, object: any, methodName: (string | boolean)?, index: any?) -> any,
	-- cleans only the thing saved under this index
	Remove: (self: JanitorObject, index: any) -> JanitorObject,
	-- cleans everything
	Destroy: (self: JanitorObject) -> (),
}
-- typeof here is never run, it only takes the type of what new() returns
type NetworkClient = typeof(Networker.client.new("" :: any, {}))
type NumberSpring = {
	Position: number, -- where the spring is right now, worked out from the time when read
	Target: number, -- where it is going
	Reset: (self: NumberSpring, target: number?) -> (), -- jumps there with no speed left
}

-- no weapon, weapon on the back, weapon in the hand
-- one value instead of a few booleans so you can't end up aiming without a weapon
type WeaponState = "Unarmed" | "Holstered" | "Aiming"

-- one crosshair, made once per target and reused every frame
type TargetEntry = {
	humanoid: Humanoid, -- health check and RootPart
	billboard: BillboardGui, -- the crosshair over the target
	image: ImageLabel, -- the crosshair picture, its colour shows if it's aimed
	lockSpring: NumberSpring, -- size of the crosshair, 1 = normal
	isAimed: boolean, -- last aimed state so the colour is only set when it changes
	lastScale: number, -- last size that was set, same reason
	janitor: JanitorObject, -- removes the billboard and the connection of this target
}

-- everything one controller keeps
type ControllerFields = {
	player: Player, -- the local player
	network: NetworkClient, -- talks to WeaponServer
	state: WeaponState,
	canFire: boolean, -- false right after a shot until the server or the delay unlocks it
	targets: { [Model]: TargetEntry }, -- every player character and bot that can get a crosshair
	rayParams: RaycastParams, -- reused for every ray, ignores our character
	crosshairFolder: Folder, -- where the billboards are kept
	hitmarker: TextLabel, -- the X
	hitmarkerTween: Tween, -- fades the X
	vfxTemplate: BasePart?, -- the shot effect, nil if it's missing in the game
	janitor: JanitorObject, -- everything the controller connected or made
}

-- settings
local ACTION_AIM = "WeaponAim" -- names for ContextActionService
local ACTION_SHOOT = "WeaponShoot"
-- right mouse and left trigger aim, left mouse and right trigger shoot
local AIM_INPUTS: { Enum.UserInputType | Enum.KeyCode } = { Enum.UserInputType.MouseButton2, Enum.KeyCode.ButtonL2 }
local SHOOT_INPUTS: { Enum.UserInputType | Enum.KeyCode } = { Enum.UserInputType.MouseButton1, Enum.KeyCode.ButtonR2 }
local AIM_LOOP_KEY = "AimLoop" -- name of the per frame connection in the janitor so it can be removed alone
local FIRE_COOLDOWN_KEY = "FireCooldown" -- same for the reload delay, adding a new one cancels the old one
local HUMANOID_WAIT = 5 -- how long a new target can take to load its humanoid
local MIN_AIM_DISTANCE = 0.1 -- closer than this .Unit would give NaN
local RANGE_SQUARED = RoundConfig.ShotRange * RoundConfig.ShotRange -- worked out once, used every frame
local LOCK_SCALE = 1.3 -- how much the aimed crosshair grows
local LOCK_SPRING_DAMPING = 0.55 -- below 1 so it bounces a bit when it locks on
local LOCK_SPRING_SPEED = 28 -- how fast it gets there
local SCALE_EPSILON = 0.002 -- smaller changes can't be seen so we don't set the size
local HITMARKER_POP = 1.8 -- the X starts this much bigger and shrinks back

-- the class, __index makes every controller find its functions here
local WeaponController = {}
WeaponController.__index = WeaponController

-- the type of one controller: its fields plus the functions of the class
export type WeaponController = typeof(setmetatable({} :: ControllerFields, WeaponController))

-- makes an instance from a table of properties
-- Parent is set last so the instance isn't redrawn after every property
local function create(className: string, properties: { [string]: any }): any
	local instance = Instance.new(className :: any)
	-- copy every property except Parent
	for property, value in properties do
		if property ~= "Parent" then
			(instance :: any)[property] = value
		end
	end
	-- now put it in the game, all properties are already set
	instance.Parent = properties.Parent
	return instance
end

-- goes down a list of child names and returns nil if one is missing
-- the list is in RoundConfig so moving the asset in studio doesn't need a code change
local function findByPath(root: Instance, path: { string }): Instance?
	local current: Instance? = root
	for _, name in path do
		-- once something is missing current stays nil to the end
		current = current and current:FindFirstChild(name)
	end
	return current
end

-- makes the controller with the hitmarker gui and the network
function WeaponController.new(player: Player): WeaponController
	-- PlayerGui can be created a moment after the player, so wait for it once here
	local playerGui = player:WaitForChild("PlayerGui")

	-- covers the top bar too so the middle of the gui is the real middle of the screen where the camera ray goes
	-- doesn't reset on spawn so it's made only once, draws over other guis
	local hitmarkerGui = create("ScreenGui", {
		Name = "Hitmarker",
		IgnoreGuiInset = true,
		ResetOnSpawn = false,
		DisplayOrder = 10,
		Parent = playerGui,
	})
	-- the X, centered, no background and invisible until we hit someone
	local hitmarker: TextLabel = create("TextLabel", {
		AnchorPoint = Vector2.new(0.5, 0.5),
		Position = UDim2.fromScale(0.5, 0.5),
		Size = UDim2.fromOffset(RoundConfig.HitmarkerSize, RoundConfig.HitmarkerSize),
		BackgroundTransparency = 1,
		Text = "X",
		TextSize = RoundConfig.HitmarkerSize,
		Font = Enum.Font.GothamBold,
		TextColor3 = RoundConfig.HitmarkerColor,
		TextTransparency = 1,
		Parent = hitmarkerGui,
	})

	-- made once and reused, the character in the filter is changed on every respawn
	-- Exclude means the ray goes through everything in the filter list
	local rayParams = RaycastParams.new()
	rayParams.FilterType = Enum.RaycastFilterType.Exclude

	-- setmetatable connects the table to the class, so self:shoot() etc. work
	local self = setmetatable(
		{
			player = player,
			network = nil :: any, -- set below, the network needs this table to exist first
			state = "Unarmed" :: WeaponState, -- the server tells us later if we have the weapon
			canFire = true,
			targets = {},
			rayParams = rayParams,
			-- just keeps the crosshairs together in PlayerGui
			crosshairFolder = create("Folder", { Name = "Crosshairs", Parent = playerGui }),
			hitmarker = hitmarker,
			-- one tween for every hit, Play() starts it again from the current values
			-- Quad Out = fast at the start and slow at the end, so the X is readable for a moment
			hitmarkerTween = TweenService:Create(
				hitmarker,
				TweenInfo.new(RoundConfig.HitmarkerTime, Enum.EasingStyle.Quad, Enum.EasingDirection.Out),
				{ TextTransparency = 1, TextSize = RoundConfig.HitmarkerSize }
			),
			vfxTemplate = nil, -- found in start(), in the background
			janitor = Janitor.new() :: any,
		} :: ControllerFields,
		WeaponController
	)

	-- the server calls functions on this object by name (WeaponGot, ShotFx, Hit, AimPitch)
	self.network = Networker.client.new("Weapon", self :: any)
	-- the guis are removed together with the controller
	self.janitor:Add(hitmarkerGui, "Destroy")
	self.janitor:Add(self.crosshairFolder, "Destroy")
	return self
end

-- the only place where the state changes
-- notifyServer is false when the server made the change, then there's no point telling it back
function WeaponController.setState(self: WeaponController, newState: WeaponState, notifyServer: boolean): ()
	local wasAiming = self.state == "Aiming"
	self.state = newState
	local isAiming = newState == "Aiming"
	-- going between no weapon and the back changes nothing here, the server moves the model
	if wasAiming == isAiming then
		return
	end

	-- start comparing the angle from 0 again, otherwise the first tilt could get skipped
	AimTiltClient.ResetSent()
	-- the server moves the weapon model to the hand or the back
	if notifyServer then
		self.network:fire("SetAiming", isAiming)
	end

	local character = self.player.Character
	if character then
		if isAiming then
			-- Action4 so walking or idle can't override the arms
			AnimationModule.Play(character, RoundConfig.HoldAnimation, { Priority = Enum.AnimationPriority.Action4 })
		else
			AnimationModule.Stop(character, RoundConfig.HoldAnimation)
		end
	end

	-- crosshairs only update while aiming, when the weapon is on the back nothing runs every frame
	if isAiming then
		-- RenderStepped runs right before the frame is drawn, so the crosshair matches the camera of that frame
		self.janitor:Add(
			RunService.RenderStepped:Connect(function()
				self:updateCrosshairs()
			end),
			"Disconnect",
			AIM_LOOP_KEY
		)
	else
		-- stop the loop and hide what it showed
		self.janitor:Remove(AIM_LOOP_KEY)
		self:hideAllCrosshairs()
	end
end

-- press takes the weapon out, release or cancel puts it back
-- always Pass because the camera also uses right mouse to turn
function WeaponController.handleAim(self: WeaponController, inputState: Enum.UserInputState): Enum.ContextActionResult
	if inputState == Enum.UserInputState.Begin and self.state == "Holstered" then
		self:setState("Aiming", true)
	elseif inputState ~= Enum.UserInputState.Begin and self.state == "Aiming" then
		-- End and Cancel both count as letting go
		self:setState("Holstered", true)
	end
	return Enum.ContextActionResult.Pass
end

-- only on press, holding the button shouldn't keep shooting
function WeaponController.handleShoot(self: WeaponController, inputState: Enum.UserInputState): Enum.ContextActionResult
	if inputState == Enum.UserInputState.Begin then
		self:shoot()
	end
	-- Pass so clicks still reach other things in the game
	return Enum.ContextActionResult.Pass
end

-- shoots from the barrel at whatever the camera looks at, returns true if the shot was sent
function WeaponController.shoot(self: WeaponController): boolean
	-- only while the weapon is in the hand and the last shot is done
	if self.state ~= "Aiming" or not self.canFire then
		return false
	end
	local character = self.player.Character
	local camera = workspace.CurrentCamera
	local weapon = character and character:FindFirstChild(RoundConfig.WeaponName)
	-- the barrel is the PrimaryPart of the weapon model
	local barrel = if weapon and weapon:IsA("Model") then weapon.PrimaryPart else nil
	if not character or not camera or not barrel then
		return false
	end

	-- first ray from the camera finds what we look at, then the shot goes from the barrel to that point
	-- shooting straight from the camera would miss close targets because the barrel is to the side
	local cameraFrame = camera.CFrame
	local castVector = cameraFrame.LookVector * RoundConfig.ShotRange -- straight forward, full range long
	local result = workspace:Raycast(cameraFrame.Position, castVector, self.rayParams)
	-- the hit point, or the end of the ray if it hit nothing (shooting at the sky)
	local aimPoint = if result then result.Position else cameraFrame.Position + castVector
	local toAim = aimPoint - barrel.Position
	-- point is basically inside the barrel, no direction to shoot in
	if toAim.Magnitude < MIN_AIM_DISTANCE then
		return false
	end

	-- lock before sending so a double click can't send two shots
	self.canFire = false
	-- the shot animation plays once on top of the hold animation
	AnimationModule.Play(
		character,
		RoundConfig.ShotAnimation,
		{ Priority = Enum.AnimationPriority.Action4, Looped = false }
	)
	-- .Unit makes the direction 1 long, times range = full range long, the server rejects anything longer
	self.network:fire("Shoot", barrel.Position, toAim.Unit * RoundConfig.ShotRange)

	-- normally the server takes the weapon away after the shot
	-- in test mode we keep it so we unlock the next shot after the same delay the server uses
	if RoundConfig.TestKeepWeapon then
		-- true = cancel the thread if the janitor is cleaned before the delay ends
		self.janitor:Add(
			task.delay(RoundConfig.WeaponRemoveDelay, function()
				self.canFire = true
			end),
			true,
			FIRE_COOLDOWN_KEY
		)
	end
	return true
end

-- adds a player character or a bot to the list and makes its crosshair
function WeaponController.trackTarget(self: WeaponController, model: Model): ()
	-- already in the list
	if self.targets[model] then
		return
	end
	-- a new character can show up a moment before its humanoid so wait a bit
	local humanoid = model:FindFirstChildOfClass("Humanoid") or model:WaitForChild("Humanoid", HUMANOID_WAIT)
	-- we waited, so check again that the model is still here and not added already
	if not humanoid or not humanoid:IsA("Humanoid") or self.targets[model] or not model:IsDescendantOf(workspace) then
		return
	end

	-- own janitor per target, so removing one target cleans only its things
	local entryJanitor: JanitorObject = Janitor.new() :: any
	-- visible through walls and the same size at any distance, hidden until we aim
	local billboard: BillboardGui = entryJanitor:Add(
		create("BillboardGui", {
			Name = model.Name,
			Size = UDim2.fromOffset(RoundConfig.CrosshairSize, RoundConfig.CrosshairSize),
			AlwaysOnTop = true,
			Enabled = false,
			Parent = self.crosshairFolder,
		}),
		"Destroy"
	)
	-- the crosshair picture fills the whole billboard, white until aimed
	local image: ImageLabel = create("ImageLabel", {
		Size = UDim2.fromScale(1, 1),
		BackgroundTransparency = 1,
		Image = RoundConfig.CrosshairIcon,
		ImageColor3 = RoundConfig.CrosshairColor,
		Parent = billboard,
	})

	-- save everything so the frame loop doesn't need to search for anything
	self.targets[model] = {
		humanoid = humanoid,
		billboard = billboard,
		image = image,
		lockSpring = Spring.new(1, LOCK_SPRING_DAMPING, LOCK_SPRING_SPEED) :: any, -- starts at normal size
		isAimed = false,
		lastScale = 1,
		janitor = entryJanitor,
	}
	-- removed from the list when it leaves the workspace (died and respawned, bot deleted)
	-- so we never have to check every frame if it still exists
	entryJanitor:Add(
		model.AncestryChanged:Connect(function()
			if not model:IsDescendantOf(workspace) then
				self:untrackTarget(model)
			end
		end),
		"Disconnect"
	)
end

-- removes a target and its crosshair
function WeaponController.untrackTarget(self: WeaponController, model: Model): ()
	local entry = self.targets[model]
	if entry then
		-- out of the list first, then destroy the billboard and the connection
		self.targets[model] = nil
		entry.janitor:Destroy()
	end
end

-- shows or hides one crosshair, red and bigger if aimed
-- runs for every target every frame so properties are only set when they change
local function applyCrosshair(entry: TargetEntry, rootPart: BasePart?, aimed: boolean): ()
	-- no root part given means this target shouldn't be shown
	local visible = rootPart ~= nil
	if entry.billboard.Enabled ~= visible then
		entry.billboard.Enabled = visible
	end
	if not rootPart then
		return
	end
	-- the root part can change when the character is rebuilt
	if entry.billboard.Adornee ~= rootPart then
		entry.billboard.Adornee = rootPart
	end
	-- colour and spring target only change when the aimed state flips
	if entry.isAimed ~= aimed then
		entry.isAimed = aimed
		entry.image.ImageColor3 = if aimed then RoundConfig.CrosshairTargetColor else RoundConfig.CrosshairColor
		-- only the target of the spring is set, it works out its position from the time by itself
		entry.lockSpring.Target = if aimed then LOCK_SCALE else 1
	end

	-- reading Position gives the spring's size right now
	local scale = entry.lockSpring.Position
	-- only resize when the change can actually be seen
	if math.abs(scale - entry.lastScale) > SCALE_EPSILON then
		entry.lastScale = scale
		local size = RoundConfig.CrosshairSize * scale
		entry.billboard.Size = UDim2.fromOffset(size, size)
	end
end

-- every frame while aiming, one cast for the whole frame and then a quick check per target
function WeaponController.updateCrosshairs(self: WeaponController): ()
	local camera = workspace.CurrentCamera
	local character = self.player.Character
	local ownHumanoid = character and character:FindFirstChildOfClass("Humanoid")
	-- RootPart works for R6, R15 and custom rigs, no part names needed
	local ownRoot = ownHumanoid and ownHumanoid.RootPart
	-- dead or loading, nothing to show
	if not camera or not ownRoot then
		self:hideAllCrosshairs()
		return
	end

	-- thick ray so it roughly matches the bigger hitbox the server checks, red means the shot would probably hit
	-- radius is half the padding because the padding is added to the whole size of a part
	local cameraFrame = camera.CFrame
	local result = workspace:Spherecast(
		cameraFrame.Position,
		RoundConfig.HitboxPadding / 2,
		cameraFrame.LookVector * RoundConfig.ShotRange,
		self.rayParams
	)
	-- the part the camera points at, or nil
	local hitInstance = result and result.Instance
	-- read once instead of once per target
	local ownPosition = ownRoot.Position

	for model, entry in self.targets do
		local rootPart = entry.humanoid.RootPart
		-- stays nil unless every check below passes
		local shown: BasePart? = nil
		-- only alive targets
		if rootPart and entry.humanoid.Health > 0 then
			local offset = rootPart.Position - ownPosition
			-- squared distance, no square root needed for a range check
			if offset:Dot(offset) <= RANGE_SQUARED then
				-- skip targets that aren't on the screen
				local _, onScreen = camera:WorldToViewportPoint(rootPart.Position)
				shown = if onScreen then rootPart else nil
			end
		end
		-- aimed if the cast hit any part of this model
		applyCrosshair(entry, shown, shown ~= nil and hitInstance ~= nil and hitInstance:IsDescendantOf(model))
	end
end

-- hides everything when we stop aiming and resets the springs so the next aim starts normal
function WeaponController.hideAllCrosshairs(self: WeaponController): ()
	for _, entry in self.targets do
		entry.billboard.Enabled = false
		entry.isAimed = false
		entry.image.ImageColor3 = RoundConfig.CrosshairColor
		-- back to normal size with no bounce left
		entry.lockSpring:Reset(1)
		entry.lastScale = 1
		entry.billboard.Size = UDim2.fromOffset(RoundConfig.CrosshairSize, RoundConfig.CrosshairSize)
	end
end

-- BodyTiltClient gives us the upper body angle
-- only sent while aiming and when AimTiltClient says it changed enough, so we don't spam the server
function WeaponController.sendAimPitch(self: WeaponController, pitch: number): ()
	if self.state == "Aiming" and AimTiltClient.CanSend(pitch) then
		self.network:fire("SetAimPitch", pitch)
	end
end

-- our respawn, the server already put the weapon on the back so we only fix our own state
-- the ray filter has to point at the new character
function WeaponController.onCharacterAdded(self: WeaponController, character: Model): ()
	self.rayParams.FilterDescendantsInstances = { character }
	-- false because the server already reset aiming on its side
	if self.state == "Aiming" then
		self:setState("Holstered", false)
	end
end

-- every character of this player becomes a target
-- the connection is saved under the player so it can be removed when they leave
function WeaponController.watchPlayer(self: WeaponController, otherPlayer: Player): ()
	-- we don't get a crosshair on ourselves
	if otherPlayer == self.player then
		return
	end
	self.janitor:Add(
		otherPlayer.CharacterAdded:Connect(function(character)
			self:trackTarget(character)
		end),
		"Disconnect",
		otherPlayer
	)
	-- the player can already have a character when we start
	-- task.spawn because trackTarget can wait for the humanoid and shouldn't block the loop
	if otherPlayer.Character then
		task.spawn(self.trackTarget, self, otherPlayer.Character)
	end
end

-- connects input, players, bots and asks the server for the start state
function WeaponController.start(self: WeaponController): ()
	-- true makes the touch buttons on phones, then the list of inputs for PC and gamepad
	ContextActionService:BindAction(ACTION_AIM, function(_, inputState: Enum.UserInputState)
		return self:handleAim(inputState)
	end, true, table.unpack(AIM_INPUTS))
	ContextActionService:BindAction(ACTION_SHOOT, function(_, inputState: Enum.UserInputState)
		return self:handleShoot(inputState)
	end, true, table.unpack(SHOOT_INPUTS))
	-- text on the touch buttons
	ContextActionService:SetTitle(ACTION_AIM, "Aim")
	ContextActionService:SetTitle(ACTION_SHOOT, "Shoot")
	-- unbinding is a function call, true tells the janitor to call it on cleanup
	self.janitor:Add(function()
		ContextActionService:UnbindAction(ACTION_AIM)
		ContextActionService:UnbindAction(ACTION_SHOOT)
	end, true)

	-- alt tab while aiming never sends the button release so put the weapon back here
	self.janitor:Add(
		UserInputService.WindowFocusReleased:Connect(function()
			self:handleAim(Enum.UserInputState.Cancel)
		end),
		"Disconnect"
	)

	-- our own respawns
	self.janitor:Add(
		self.player.CharacterAdded:Connect(function(character)
			self:onCharacterAdded(character)
		end),
		"Disconnect"
	)
	-- the character can already exist, then CharacterAdded won't fire for it
	if self.player.Character then
		self:onCharacterAdded(self.player.Character)
	end

	-- the target list is kept up to date by events so we don't build a new list every frame
	self.janitor:Add(
		Players.PlayerAdded:Connect(function(otherPlayer)
			self:watchPlayer(otherPlayer)
		end),
		"Disconnect"
	)
	-- removes the CharacterAdded connection saved under this player
	self.janitor:Add(
		Players.PlayerRemoving:Connect(function(otherPlayer)
			self.janitor:Remove(otherPlayer)
		end),
		"Disconnect"
	)
	-- players that joined before us
	for _, otherPlayer in Players:GetPlayers() do
		self:watchPlayer(otherPlayer)
	end

	-- bots are models with this tag, the server uses the same tag for hits
	local tag = RoundConfig.ShootTargetTag
	-- a bot spawned or got the tag
	self.janitor:Add(
		CollectionService:GetInstanceAddedSignal(tag):Connect(function(instance)
			if instance:IsA("Model") then
				self:trackTarget(instance)
			end
		end),
		"Disconnect"
	)
	-- a bot lost the tag (AncestryChanged covers deleted bots)
	self.janitor:Add(
		CollectionService:GetInstanceRemovedSignal(tag):Connect(function(instance)
			if instance:IsA("Model") then
				self:untrackTarget(instance)
			end
		end),
		"Disconnect"
	)
	-- bots that already exist
	for _, instance in CollectionService:GetTagged(tag) do
		if instance:IsA("Model") then
			task.spawn(self.trackTarget, self, instance)
		end
	end

	-- these wait, so they run in the background and input works right away
	task.spawn(function()
		-- if WeaponGot came first it's newer, so only set the state if we still have nothing
		local hasWeapon = self.network:fetch("GetHasWeapon")
		if hasWeapon == true and self.state == "Unarmed" then
			self:setState("Holstered", false)
		end
		-- has to be a part so it can be moved with a CFrame
		local vfx = findByPath(ReplicatedStorage, RoundConfig.ShotVfxPath)
		if vfx and vfx:IsA("BasePart") then
			self.vfxTemplate = vfx
			-- load it now so the first shot isn't empty
			ContentProvider:PreloadAsync({ vfx })
		end
		-- same for the animations, otherwise the first aim has a delay
		AnimationModule.Preload({ RoundConfig.HoldAnimation, RoundConfig.ShotAnimation })
	end)
end

-- removes everything this controller made
function WeaponController.destroy(self: WeaponController): ()
	-- targets first so every billboard is removed too
	for model in self.targets do
		self:untrackTarget(model)
	end
	self.janitor:Destroy()
end

-- the functions below are called by the server by name, so they keep the same names as on the server

-- server says we got the weapon or lost it, it already fixed its side so nothing is sent back
function WeaponController.WeaponGot(self: WeaponController, got: boolean): ()
	self:setState(if got then "Holstered" else "Unarmed", false)
	-- new weapon or no weapon, either way the old shot lock doesn't matter anymore
	self.canFire = true
	self.janitor:Remove(FIRE_COOLDOWN_KEY)
end

-- server says someone shot (us too), play the vfx in front of the barrel
function WeaponController.ShotFx(self: WeaponController, origin: Vector3, endPoint: Vector3): ()
	local template = self.vfxTemplate
	-- no vfx means no effect but the shot still works, two equal points have no direction
	if not template or origin == endPoint then
		return
	end
	-- the direction of the shot and a point some studs along it
	local direction = (endPoint - origin).Unit
	local position = origin + direction * RoundConfig.ShotVfxDistance

	-- only an effect, nothing can hit it, touch it or raycast it
	local vfx = template:Clone()
	vfx.Anchored = true
	vfx.CanCollide = false
	vfx.CanQuery = false
	vfx.CanTouch = false
	-- face along the shot, then turn the part by the offset so its particles point the same way
	vfx.CFrame = CFrame.lookAt(position, position + direction) * RoundConfig.ShotVfxOffset
	vfx.Parent = workspace

	-- fire every particle emitter inside once
	for _, emitter in vfx:GetDescendants() do
		if emitter:IsA("ParticleEmitter") then
			-- an emitter can set its own count with an EmitCount attribute
			local count = emitter:GetAttribute("EmitCount")
			emitter:Emit(if type(count) == "number" then count else RoundConfig.ShotVfxEmitCount)
		end
	end
	-- delete the copy when the particles are done
	Debris:AddItem(vfx, RoundConfig.ShotVfxLifetime)
end

-- server says our shot took a life, the X shows up big and then shrinks and fades
function WeaponController.Hit(self: WeaponController): ()
	-- stop the last fade if two hits come quickly
	self.hitmarkerTween:Cancel()
	-- start values, fully visible and bigger
	self.hitmarker.TextTransparency = 0
	self.hitmarker.TextSize = RoundConfig.HitmarkerSize * HITMARKER_POP
	-- tween back to normal size and invisible
	self.hitmarkerTween:Play()
end

-- another player's upper body angle, AimTiltClient moves their joints
function WeaponController.AimPitch(_self: WeaponController, otherPlayer: Player, pitch: number): ()
	AimTiltClient.SetOtherPitch(otherPlayer, pitch)
end

-- what other scripts use, BodyTiltClient and CameraEffects only need to know if we're aiming
-- nil until init() runs
local activeController: WeaponController? = nil

local WeaponSystemClient = {}

-- true if the weapon is in the hand
function WeaponSystemClient.isEquipped(): boolean
	return activeController ~= nil and activeController.state == "Aiming"
end

-- passes the angle to the controller
function WeaponSystemClient.sendAimPitch(pitch: number): ()
	if activeController then
		activeController:sendAimPitch(pitch)
	end
end

-- called by the Initializer, makes the controller for the local player and starts it
function WeaponSystemClient.init(): ()
	local controller = WeaponController.new(Players.LocalPlayer)
	controller:start()
	-- set last so other scripts only see a ready controller
	activeController = controller
end

return WeaponSystemClient
