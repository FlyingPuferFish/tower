--!strict

--Autor

--Roblox: UltraWinterR
--Discord: flyingpuferfish


-- shotgun on the client, holding the right mouse button puts the weapon in the hand and plays the hold animation
-- left click while aiming shoots and the server checks the hit
-- while aiming every other player and bot in range gets a crosshair that turns red on the one you aim at
-- a hit shows an X in the middle of the screen
-- the body tilt is in AimTiltClient, this file only sends and receives the angle

-- services
local CollectionService = game:GetService("CollectionService")
local ContentProvider = game:GetService("ContentProvider")
local Debris = game:GetService("Debris")
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local UserInputService = game:GetService("UserInputService")

-- modules
local Networker = require(ReplicatedStorage.Packages.Networker) -- talks to WeaponServer
local AnimationModule = require(ReplicatedStorage.Modules.AnimationModule) -- plays and stops animations
local RoundConfig = require(ReplicatedStorage.GameData.RoundConfig) -- range, hitbox, crosshair and hitmarker settings
local AimTiltClient = require(script.Parent.AimTiltClient) -- upper body tilt while aiming

-- settings
local HOLD_ANIMATION = 138783548516740
local SHOT_VFX_NAME = "Slash"
local SHOT_VFX_DISTANCE = 60
local SHOT_VFX_OFFSET = CFrame.Angles(math.rad(90), 0, 0)
local SHOT_VFX_EMIT_COUNT = 20
local SHOT_VFX_LIFETIME = 2

-- state
local player = Players.LocalPlayer
local network: any = nil
local hasWeapon = false
local equipped = false
local shotFired = false
local hitmarker: TextLabel? = nil
local crosshairs: { [Model]: ImageLabel } = {}

local WeaponSystemClient = {}

-- returns true if the weapon is in the hand, false if on the back or gone
function WeaponSystemClient.IsEquipped(): boolean
	return equipped
end

-- BodyTiltClient calls this with our upper body angle
function WeaponSystemClient.SendAimPitch(pitch: number)
	-- only when aiming and AimTiltClient says the angle changed enough so we don't spam the server
	if network and equipped and AimTiltClient.CanSend(pitch) then
		network:fire("SetAimPitch", pitch)
	end
end

-- server sends another player's upper body angle
function WeaponSystemClient.AimPitch(_self: any, otherPlayer: Player, pitch: number)
	AimTiltClient.SetOtherPitch(otherPlayer, pitch)
end

-- puts the weapon in the hand with true or on the back with false
function WeaponSystemClient.EquipWeapon(equip: boolean)
	-- nothing to do if the network isn't ready, the weapon is already there or we have no weapon to take out
	if not network or equip == equipped or (equip and not hasWeapon) then
		return
	end
	-- save the state, reset the last sent angle and tell the server to move the weapon
	equipped = equip
	AimTiltClient.ResetSent()
	network:fire("SetAiming", equip)

	local character = player.Character
	if not character then
		return
	end
	-- start the hold animation when taking it out, stop it when putting it back
	if equip then
		AnimationModule.Play(character, HOLD_ANIMATION, { Priority = Enum.AnimationPriority.Action4 })
	else
		AnimationModule.Stop(character, HOLD_ANIMATION)
	end
end

-- finds the shot vfx part or returns nil
local function GetShotVfx(): BasePart?
	-- go folder by folder, each one can be missing
	local assets = ReplicatedStorage:FindFirstChild("Assets")
	local folder = assets and assets:FindFirstChild("VFX")
	local vfx = folder and folder:FindFirstChild(SHOT_VFX_NAME)
	-- has to be a part so it can be moved with a CFrame
	if vfx and vfx:IsA("BasePart") then
		return vfx
	end
	return nil
end

-- server says someone shot, this one too, so play the vfx in front of the barrel
function WeaponSystemClient.ShotFx(_self: any, origin: Vector3, endPoint: Vector3)
	-- two equal points have no direction and .Unit would give NaN
	if origin == endPoint then
		return
	end
	-- no vfx in Assets means no effect but the shot still works
	local template = GetShotVfx()
	if not template then
		return
	end
	-- shot direction and the point SHOT_VFX_DISTANCE studs along it
	local direction = (endPoint - origin).Unit
	local position = origin + direction * SHOT_VFX_DISTANCE

	-- the copy stays in place and nothing can hit or touch it
	local vfx = template:Clone()
	vfx.Anchored = true
	vfx.CanCollide = false
	vfx.CanQuery = false
	vfx.CanTouch = false
	-- face along the shot and turn it by the offset
	vfx.CFrame = CFrame.lookAt(position, position + direction) * SHOT_VFX_OFFSET
	vfx.Parent = workspace

	-- fire every particle emitter inside once
	for _, emitter in vfx:GetDescendants() do
		if emitter:IsA("ParticleEmitter") then
			-- an emitter can set its own count with an EmitCount attribute
			emitter:Emit(emitter:GetAttribute("EmitCount") or SHOT_VFX_EMIT_COUNT)
		end
	end
	-- delete the copy after a while
	Debris:AddItem(vfx, SHOT_VFX_LIFETIME)
end

-- makes the hitmarker the first time, an X in the middle of the screen that starts hidden
local function GetHitmarker(): TextLabel
	-- already made so reuse it
	if hitmarker then
		return hitmarker
	end
	-- screen gui that covers the top bar too, stays after respawn and draws over other guis
	local gui = Instance.new("ScreenGui")
	gui.Name = "Hitmarker"
	gui.IgnoreGuiInset = true
	gui.ResetOnSpawn = false
	gui.DisplayOrder = 10

	-- the X itself, centered, no background, invisible until we hit someone
	local label = Instance.new("TextLabel")
	label.AnchorPoint = Vector2.new(0.5, 0.5)
	label.Position = UDim2.fromScale(0.5, 0.5)
	label.Size = UDim2.fromOffset(RoundConfig.HitmarkerSize, RoundConfig.HitmarkerSize)
	label.BackgroundTransparency = 1
	label.Text = "X"
	label.TextSize = RoundConfig.HitmarkerSize
	label.Font = Enum.Font.GothamBold
	label.TextColor3 = RoundConfig.HitmarkerColor
	label.TextTransparency = 1
	label.Parent = gui

	-- only on our screen, save it for the next hits
	gui.Parent = player:WaitForChild("PlayerGui")
	hitmarker = label
	return label
end

-- server says our shot took a life, show the X and fade it out
function WeaponSystemClient.Hit(_self: any)
	-- fully visible right away then fades out over HitmarkerTime
	local label = GetHitmarker()
	label.TextTransparency = 0
	TweenService:Create(label, TweenInfo.new(RoundConfig.HitmarkerTime), { TextTransparency = 1 }):Play()
end

-- server says we got the weapon or lost it
function WeaponSystemClient.WeaponGot(_self: any, got: boolean)
	-- the weapon is on the back now or gone so it's not in the hand and not shot yet
	hasWeapon = got
	equipped = false
	shotFired = false
	-- stop the hold animation if we have a character
	if player.Character then
		AnimationModule.Stop(player.Character, HOLD_ANIMATION)
	end
end

-- shoots from the barrel at whatever the camera looks at
local function Shoot()
	-- no shot if the network isn't ready, we aren't aiming, the last shot isn't done or there's no character or camera
	local character = player.Character
	local camera = workspace.CurrentCamera
	if not network or not equipped or shotFired or not character or not camera then
		return
	end
	-- the barrel is the PrimaryPart of the weapon model, no weapon means no shot
	local weapon = character:FindFirstChild("Weapon")
	local barrel = weapon and weapon:IsA("Model") and weapon.PrimaryPart
	if not barrel then
		return
	end

	-- ray straight out of the camera that ignores our own character
	local params = RaycastParams.new()
	params.FilterDescendantsInstances = { character }
	local cameraRay = camera.CFrame.LookVector * RoundConfig.ShotRange
	local result = workspace:Raycast(camera.CFrame.Position, cameraRay, params)
	-- aim at what the ray hit or at the end of the ray if it hit nothing
	local aimPoint = if result then result.Position else camera.CFrame.Position + cameraRay
	-- point is basically inside the barrel and .Unit would give NaN
	if (aimPoint - barrel.Position).Magnitude < 0.1 then
		return
	end
	-- from the barrel towards the aim point, full range long
	local direction = (aimPoint - barrel.Position).Unit * RoundConfig.ShotRange

	-- lock the next click, play the shot animation once and send the shot to the server
	shotFired = true
	AnimationModule.Play(character, RoundConfig.ShotAnimation, { Priority = Enum.AnimationPriority.Action4, Looped = false })
	network:fire("Shoot", barrel.Position, direction)
	-- in test mode we keep the weapon so unlock the next shot after a short delay
	if RoundConfig.TestKeepWeapon then
		task.delay(RoundConfig.WeaponRemoveDelay, function()
			shotFired = false
		end)
	end
end

-- everything that can get a crosshair, other players and bots
local function GetTargets(): { Model }
	local targets: { Model } = {}
	-- every other player that has a character
	for _, otherPlayer in Players:GetPlayers() do
		if otherPlayer ~= player and otherPlayer.Character then
			table.insert(targets, otherPlayer.Character)
		end
	end
	-- bots are models with the ShootTargetTag tag
	for _, bot in CollectionService:GetTagged(RoundConfig.ShootTargetTag) do
		if bot:IsA("Model") then
			table.insert(targets, bot)
		end
	end
	return targets
end

-- crosshair image over the target's torso, made the first time and put in PlayerGui so only we see it
local function GetCrosshair(target: Model, torso: BasePart): ImageLabel
	-- already made so reuse it
	local image = crosshairs[target]
	if image then
		return image
	end
	-- billboard over the torso, same size at any distance and visible through walls
	local gui = Instance.new("BillboardGui")
	gui.Name = "Crosshair"
	gui.Size = UDim2.fromOffset(RoundConfig.CrosshairSize, RoundConfig.CrosshairSize)
	gui.AlwaysOnTop = true
	gui.Adornee = torso
	gui.Parent = player:WaitForChild("PlayerGui")

	-- the crosshair image fills the whole billboard
	image = Instance.new("ImageLabel")
	image.Size = UDim2.fromScale(1, 1)
	image.BackgroundTransparency = 1
	image.Image = RoundConfig.CrosshairIcon
	image.Parent = gui

	crosshairs[target] = image
	return image
end

-- runs every frame, hides all crosshairs and then shows the ones in range while aiming
local function UpdateCrosshairs()
	-- hide every crosshair first and delete the ones whose target left or got removed
	for target, image in crosshairs do
		image.Visible = false
		if not target.Parent then
			-- the billboard is the image's parent so delete that
			if image.Parent then
				image.Parent:Destroy()
			end
			crosshairs[target] = nil
		end
	end

	-- not aiming or no camera or character means nothing to show
	local camera = workspace.CurrentCamera
	local character = player.Character
	local root = character and character:FindFirstChild("HumanoidRootPart")
	if not equipped or not camera or not character or not root or not root:IsA("BasePart") then
		return
	end

	-- thick ray out of the camera that ignores us, thick so it roughly matches the server hitbox
	local params = RaycastParams.new()
	params.FilterDescendantsInstances = { character }
	local cameraRay = camera.CFrame.LookVector * RoundConfig.ShotRange
	local result = workspace:Spherecast(camera.CFrame.Position, RoundConfig.HitboxPadding / 2, cameraRay, params)

	-- go through every player and bot
	for _, target in GetTargets() do
		local humanoid = target:FindFirstChildOfClass("Humanoid")
		local torso = target:FindFirstChild("Torso")
		-- only alive targets with a torso that are in range
		if
			humanoid
			and humanoid.Health > 0
			and torso
			and torso:IsA("BasePart")
			and (torso.Position - root.Position).Magnitude <= RoundConfig.ShotRange
		then
			-- show it, red if the ray hit this target and white if not
			local image = GetCrosshair(target, torso)
			local isAimed = result ~= nil and result.Instance:IsDescendantOf(target)
			image.Visible = true
			image.ImageColor3 = if isAimed then RoundConfig.CrosshairTargetColor else RoundConfig.CrosshairColor
		end
	end
end

-- right button takes the weapon out and left button shoots
local function OnInputBegan(input: InputObject, gameProcessed: boolean)
	-- the game already used this click, like chat or a button
	if gameProcessed then
		return
	end
	-- right button aims and left button shoots
	if input.UserInputType == Enum.UserInputType.MouseButton2 then
		WeaponSystemClient.EquipWeapon(true)
	elseif input.UserInputType == Enum.UserInputType.MouseButton1 then
		Shoot()
	end
end

-- letting go of the right button puts the weapon back
local function OnInputEnded(input: InputObject)
	-- only the right button matters here
	if input.UserInputType == Enum.UserInputType.MouseButton2 then
		WeaponSystemClient.EquipWeapon(false)
	end
end

-- connects the network, input and crosshairs
function WeaponSystemClient.init()
	-- messages from the server call the functions in this table
	network = Networker.client.new("Weapon", WeaponSystemClient)
	-- in the background ask the server if we have the weapon and then load the vfx so the first shot isn't empty
	task.spawn(function()
		hasWeapon = network:fetch("GetHasWeapon")
		local vfx = GetShotVfx()
		-- nothing to load if the vfx is missing
		if vfx then
			ContentProvider:PreloadAsync({ vfx })
		end
	end)

	-- mouse buttons
	UserInputService.InputBegan:Connect(OnInputBegan)
	UserInputService.InputEnded:Connect(OnInputEnded)
	-- alt tab while aiming never sends the button release so put the weapon back here
	UserInputService.WindowFocusReleased:Connect(function()
		WeaponSystemClient.EquipWeapon(false)
	end)
	-- new character after death starts with the weapon on the back
	player.CharacterAdded:Connect(function()
		equipped = false
	end)
	-- update the crosshairs every frame
	RunService.RenderStepped:Connect(UpdateCrosshairs)
end

return WeaponSystemClient
