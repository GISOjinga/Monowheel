-- Discord Username: justjinga | Discord Displayname: GIS_jinga | Roblox: GIS_jinga
--!strict

--[[
	Controls the local rider's monowheel for one seat session. The place
	supplies the vehicle rig. The controller borrows its constraints and camera
	for the ride and restores their settings when the session ends.
]]

local Players = game:GetService('Players');
local RunService = game:GetService('RunService');
local UserInputService = game:GetService('UserInputService');
local Workspace = game:GetService('Workspace');

local DEFAULT_SPEED = 50
local BOOST_MULTIPLIER = 1.5
local BRAKE_MULTIPLIER = 0.5
local MAX_FUEL = 100
local FUEL_CONSUMPTION_RATE = 5
local BOOST_FUEL_RATE = 10
local STEERING_RATE = 2.5
local DRIVE_RESPONSE_RATE = 5
local GROUND_RAY_LENGTH = 6
-- An up component of 0.5 corresponds to a surface slope of 60 degrees.
local MAX_CLIMB_NORMAL_Y = 0.5
local WALL_PROBE_DIRECTIONS = {
	Vector3.new(0, 0, -1),
	Vector3.new(0, 0.1, -1).Unit,
	Vector3.new(0, -0.1, -1).Unit,
}
local DIRECTION_EPSILON = 0.01
local REFERENCE_FRAME_RATE = 60
local SURFACE_BLEND = 0.1
local CAMERA_BLEND = 0.2
local CAMERA_FOLLOW_DISTANCE = 10
local CAMERA_WALL_CLEARANCE = 0.3
local SPEEDOMETER_INTERVAL = 0.1
local INDICATOR_INTERVAL = 0.5
local INDICATOR_COLOR = Color3.fromRGB(255, 200, 0)
local HEADLIGHT_RANGE = 15
local MAX_DURABILITY = 100
local IMPACT_SPEED = 100
local IMPACT_COOLDOWN = 0.75

type VehicleToggles = {
	Camera: boolean,
	Movement: boolean,
	ClimbWalls: boolean,
	Boost: boolean,
	IndicatorLeft: boolean,
	IndicatorRight: boolean,
}

type Indicators = { Left: Frame, Right: Frame }

type RideDisplays = {
	speedometer: BillboardGui,
	indicators: BillboardGui,
	owned: { Instance },
}

type CameraPose = { frame: CFrame, focus: CFrame }

--[[
	The demo can read ride telemetry and set driving options through the
	controller. PascalCase keys are part of the original interface.
]]
export type VehicleController = {
	Character: Model,
	Vehicle: Model,
	Humanoid: Humanoid,
	Seat: VehicleSeat,
	MonoRoot: BasePart,
	Wheel: BasePart,
	Align: AlignOrientation,
	VectorForce: VectorForce,
	Params: RaycastParams,
	Toggle: VehicleToggles,
	Speed: number,
	LinearVelocity: Vector3,
	Fuel: number,
	Durability: number,
	LastImpactAt: number,
	Climbing: boolean,
	LowFriction: boolean?,
	OriginalWheelProperties: PhysicalProperties?,
	OriginalAlignCFrame: CFrame,
	OriginalAlignMode: Enum.OrientationAlignmentMode,
	OriginalAlignAttachment: Attachment?,
	OriginalForce: Vector3,
	OriginalForceAttachment: Attachment?,
	OriginalForceRelativeTo: Enum.ActuatorRelativeTo,
	OriginalForceAtCenter: boolean,
	Camera: Camera?,
	OriginalCameraType: Enum.CameraType?,
	OriginalCameraSubject: (Humanoid | BasePart)?,
	Headlights: SpotLight,
	OwnsHeadlights: boolean,
	OriginalHeadlightState: boolean,
	OriginalHeadlightRange: number,
	Horn: Sound?,
	SpeedUI: TextLabel,
	NextUIUpdate: number,
	IndicatorGui: Indicators,
	NextIndicatorToggle: number,
	RenderName: string,
	TouchConnection: RBXScriptConnection?,
	InputConnection: RBXScriptConnection?,
	Destroyed: boolean,
	destroy: (self: VehicleController) -> (),
	Destroy: (self: VehicleController) -> (),
	_displays: RideDisplays,
	_slideProperties: PhysicalProperties,
	_originalAlignType: Enum.AlignType,
	_cameraPose: CameraPose?,
	_visualSpeed: number,
	_renderBound: boolean,
	_simulationConnection: RBXScriptConnection?,
	_seatConnection: RBXScriptConnection?,
}

local nextVehicleId = 0
local activeVehicle: VehicleController? = nil

local function createRaycastParams(character: Model, monowheel: Model): RaycastParams
	local raycastParameters = RaycastParams.new()
	-- Both ray systems need a clear path through the rider and the vehicle.
	raycastParameters.ExcludeInstances = { character, monowheel }
	-- Queryable trigger parts should neither lift the rig nor clip the view.
	raycastParameters.RespectCanCollide = true
	return raycastParameters
end

local function findSurfaceNormal(
	rootFrame: CFrame,
	speed: number,
	raycastParameters: RaycastParams,
	canClimb: boolean
): Vector3?
	local origin = rootFrame.Position
	if canClimb then
		local reach = math.clamp(speed * 0.2, 6, 18)
		-- Probe straight ahead first and treat shallow ramps as ground.
		for _, probe in ipairs(WALL_PROBE_DIRECTIONS) do
			local direction = rootFrame:VectorToWorldSpace(probe) * reach
			local hit = Workspace:Raycast(origin, direction, raycastParameters)
			if hit and hit.Normal.Y <= MAX_CLIMB_NORMAL_Y then
				return hit.Normal
			end
		end
	end
	-- Local down still finds the wall once the wheel has turned onto it.
	local groundDirection = -rootFrame.UpVector * GROUND_RAY_LENGTH
	local hit = Workspace:Raycast(origin, groundDirection, raycastParameters)
	return if hit then hit.Normal else nil
end

local function createSlideProperties(wheel: BasePart): PhysicalProperties
	-- Preserve the wheel's mass and bounce when switching to low friction.
	local properties = wheel.CurrentPhysicalProperties
	return PhysicalProperties.new(
		properties.Density,
		0,
		properties.Elasticity,
		math.max(properties.FrictionWeight, 1),
		properties.ElasticityWeight,
		properties.AcousticAbsorption
	)
end

local function getFrameBlend(referenceBlend: number, deltaTime: number): number
	-- Scale the remaining error so two short steps equal one longer step.
	return 1 - (1 - referenceBlend) ^ (deltaTime * REFERENCE_FRAME_RATE)
end

local function projectOntoSurface(direction: Vector3, normal: Vector3): Vector3
	-- The dot product gives the component into the surface to remove.
	return direction - normal * direction:Dot(normal)
end

local function updateOrientation(
	vehicle: VehicleController,
	rootFrame: CFrame,
	normal: Vector3?,
	deltaTime: number
): ()
	local canSteer = vehicle.Toggle.Movement and vehicle.Fuel > 0
	local steer = if canSteer then vehicle.Seat.SteerFloat else 0
	if not normal and steer == 0 then
		return
	end

	local align = vehicle.Align
	local attachment = align.Attachment0
	if not attachment then
		return
	end

	-- Work in the rig's axes. The constraint goal is for the attachment,
	-- so undo its local rotation before tilting and steering the chassis.
	local attachmentRotation = attachment.CFrame.Rotation
	local currentGoal = align.CFrame
	local rigGoal = currentGoal * attachmentRotation:Inverse()
	if normal then
		local tangent = projectOntoSurface(rootFrame.LookVector, normal)
		-- At head-on contact the rig's up axis gives the wheel a way to climb.
		if tangent.Magnitude < DIRECTION_EPSILON then
			tangent = projectOntoSurface(rootFrame.UpVector, normal)
		end
		local target = CFrame.lookAt(Vector3.zero, tangent.Unit, normal)
		rigGoal = rigGoal:Lerp(target, getFrameBlend(SURFACE_BLEND, deltaTime))
	end
	if steer ~= 0 then
		rigGoal *= CFrame.Angles(0, -steer * deltaTime * STEERING_RATE, 0)
	end

	local goal = rigGoal * attachmentRotation
	if goal ~= currentGoal then
		align.CFrame = goal
	end
end

local function updateSurface(
	vehicle: VehicleController,
	rootFrame: CFrame,
	throttle: number,
	speed: number
): Vector3?
	-- Require both forward input and fuel before countering gravity.
	local canClimb = vehicle.Toggle.ClimbWalls and throttle > 0 and vehicle.Fuel > 0
	local normal = findSurfaceNormal(rootFrame, speed, vehicle.Params, canClimb)
	local climbing = canClimb and normal ~= nil and normal.Y <= MAX_CLIMB_NORMAL_Y
	vehicle.Climbing = climbing
	local lowFriction = climbing or normal == nil
	if vehicle.LowFriction ~= lowFriction then
		vehicle.LowFriction = lowFriction
		local original = vehicle.OriginalWheelProperties
		local properties = if lowFriction then vehicle._slideProperties else original
		-- Nil restores the wheel's material properties on ground contact.
		vehicle.Wheel.CustomPhysicalProperties = properties :: PhysicalProperties
	end

	local force = Vector3.zero
	if climbing then
		local mass = vehicle.MonoRoot.AssemblyMass
		-- An anchored assembly has infinite mass and cannot take a lift force.
		if mass < math.huge then
			force = Vector3.new(0, mass * Workspace.Gravity, 0)
		end
	end
	if vehicle.VectorForce.Force ~= force then
		vehicle.VectorForce.Force = force
	end

	return normal
end

local function updateMovement(
	vehicle: VehicleController,
	forward: Vector3,
	throttle: number,
	deltaTime: number
): ()
	if not vehicle.Toggle.Movement then
		return
	end

	if vehicle.Fuel <= 0 then
		vehicle.Toggle.Movement = false
		return
	end

	local boosting = vehicle.Toggle.Boost
		and throttle > 0
		and UserInputService:IsKeyDown(Enum.KeyCode.LeftShift)
		and not UserInputService:GetFocusedTextBox()
	local speedFactor = throttle
	local fuelRate = math.abs(throttle) * FUEL_CONSUMPTION_RATE
	if boosting then
		speedFactor *= BOOST_MULTIPLIER
		fuelRate += BOOST_FUEL_RATE
	elseif throttle < 0 then
		speedFactor *= BRAKE_MULTIPLIER
	end

	-- Use only the portion of the simulation step the remaining fuel can cover.
	local driveTime = if fuelRate > 0
		then math.min(deltaTime, vehicle.Fuel / fuelRate)
		else deltaTime
	vehicle.Fuel = math.max(0, vehicle.Fuel - fuelRate * deltaTime)

	local targetVelocity = forward * (speedFactor * vehicle.Speed)
	if not vehicle.Climbing then
		-- Use the existing Y speed so a tilted rig cannot add lift on its own.
		targetVelocity = Vector3.new(targetVelocity.X, vehicle.LinearVelocity.Y, targetVelocity.Z)
	end

	-- Cap the blend during a slow frame to avoid overshooting the target.
	local blend = math.clamp(driveTime * DRIVE_RESPONSE_RATE, 0, 1)
	vehicle.MonoRoot.AssemblyLinearVelocity = vehicle.LinearVelocity:Lerp(targetVelocity, blend)
	if vehicle.Fuel <= 0 then
		vehicle.Toggle.Movement = false
	end
end

local function releaseCamera(vehicle: VehicleController): ()
	local camera, originalType = vehicle.Camera, vehicle.OriginalCameraType
	local originalSubject, originalPose = vehicle.OriginalCameraSubject, vehicle._cameraPose
	vehicle.Camera, vehicle._cameraPose = nil, nil
	vehicle.OriginalCameraType, vehicle.OriginalCameraSubject = nil, nil

	-- A replacement camera may have been destroyed, and another system can
	-- take over the existing camera by switching its mode.
	if not camera or not camera.Parent or not originalType then
		return
	end
	if camera.CameraType ~= Enum.CameraType.Scriptable then
		return
	end

	if originalPose then
		camera.CFrame = originalPose.frame
		camera.Focus = originalPose.focus
	end
	if originalSubject and originalSubject.Parent then
		camera.CameraSubject = originalSubject
	end
	camera.CameraType = originalType
end

local function claimCamera(vehicle: VehicleController): Camera?
	local camera: Camera? = if vehicle.Toggle.Camera then Workspace.CurrentCamera else nil
	if not camera then
		releaseCamera(vehicle)
		return nil
	end
	if camera == vehicle.Camera then
		return if camera.CameraType == Enum.CameraType.Scriptable then camera else nil
	end

	-- Return the previous camera to its owner if the active camera changes.
	releaseCamera(vehicle)

	vehicle.Camera = camera
	-- Restore the view mode and tracking target together at the end of a ride.
	local originalType = camera.CameraType
	vehicle.OriginalCameraType = originalType
	vehicle.OriginalCameraSubject = camera.CameraSubject
	if originalType == Enum.CameraType.Scriptable or originalType == Enum.CameraType.Fixed then
		-- Fixed and scripted cameras need their original pose returned.
		vehicle._cameraPose = { frame = camera.CFrame, focus = camera.Focus }
	end
	camera.CameraType = Enum.CameraType.Scriptable
	return camera
end

local function updateCamera(vehicle: VehicleController, deltaTime: number): ()
	if vehicle.Destroyed or vehicle.Seat.Occupant ~= vehicle.Humanoid then
		return
	end
	local camera = claimCamera(vehicle)
	if not camera then
		return
	end

	-- Lift and pull back the camera as speed increases to expose more track.
	local rootFrame = vehicle.MonoRoot.CFrame
	local speed = vehicle._visualSpeed
	local height = 2 + math.min(speed ^ 0.2, 5)
	local followDistance = CAMERA_FOLLOW_DISTANCE * (speed + 1) ^ 0.1
	local target = rootFrame:PointToWorldSpace(Vector3.new(0, height, 0))
	local offset = Vector3.new(2, height * 0.5, followDistance)
	local desiredPosition = rootFrame:PointToWorldSpace(offset)
	local blend = getFrameBlend(CAMERA_BLEND, deltaTime)
	local position = camera.CFrame.Position:Lerp(desiredPosition, blend)
	if (position - target).Magnitude < DIRECTION_EPSILON then
		position = desiredPosition
	end

	-- Clip the smoothed position so a newly blocked view clears this frame.
	local hit = Workspace:Raycast(target, position - target, vehicle.Params)
	if hit then
		local clearance = math.min(CAMERA_WALL_CLEARANCE, hit.Distance * 0.5)
		position = hit.Position + hit.Normal * clearance
	end

	local view = target - position
	local forward = if view.Magnitude < DIRECTION_EPSILON then rootFrame.LookVector else view.Unit
	-- A nearly vertical view needs another reference up axis to form a basis.
	local up = if math.abs(forward:Dot(rootFrame.UpVector)) > 0.999
		then rootFrame.LookVector
		else rootFrame.UpVector
	camera.CFrame = CFrame.lookAlong(position, forward, up)
	-- Scriptable cameras supply a focus point for Roblox's render priorities.
	camera.Focus = CFrame.new(target)
end

local function createIndicator(billboard: BillboardGui, horizontalOffset: number): Frame
	local frame = Instance.new("Frame")
	frame.Size = UDim2.fromScale(0.4, 1)
	frame.Position = UDim2.fromScale(horizontalOffset, 0)
	frame.BackgroundColor3 = INDICATOR_COLOR
	frame.Visible = false
	frame.Parent = billboard
	return frame
end

local function createDisplays(root: BasePart): (TextLabel, Indicators, RideDisplays)
	local speedometer = Instance.new("BillboardGui")
	speedometer.Name = "Speedometer"
	speedometer.Adornee = root
	speedometer.Size = UDim2.fromOffset(100, 40)
	speedometer.StudsOffset = Vector3.new(0, 2, 0)
	speedometer.AlwaysOnTop = true
	local label = Instance.new("TextLabel")
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundTransparency = 1
	label.TextScaled = true
	label.Font = Enum.Font.Arcade
	label.TextColor3 = Color3.new(1, 1, 1)
	label.Text = "0 studs/s"
	label.Parent = speedometer

	local billboard = Instance.new("BillboardGui")
	billboard.Size = UDim2.fromOffset(50, 20)
	billboard.AlwaysOnTop = true
	local indicators = {
		Left = createIndicator(billboard, 0),
		Right = createIndicator(billboard, 0.6),
	}
	return label, indicators, {
		speedometer = speedometer,
		indicators = billboard,
		owned = { label, indicators.Left, indicators.Right, speedometer, billboard },
	}
end

local function updateDisplays(vehicle: VehicleController, speed: number): ()
	local now = os.clock()
	if now >= vehicle.NextUIUpdate then
		local display = vehicle.SpeedUI
		local text = string.format("%d studs/s", math.floor(speed))
		if display.Text ~= text then
			display.Text = text
		end
		vehicle.NextUIUpdate = now + SPEEDOMETER_INTERVAL
	end

	if now >= vehicle.NextIndicatorToggle then
		local indicators, toggles = vehicle.IndicatorGui, vehicle.Toggle
		-- Keep the selected turn separate from its blink phase.
		indicators.Left.Visible = toggles.IndicatorLeft and not indicators.Left.Visible
		indicators.Right.Visible = toggles.IndicatorRight and not indicators.Right.Visible
		vehicle.NextIndicatorToggle = now + INDICATOR_INTERVAL
	end
end

local function configureConstraints(vehicle: VehicleController, attachment: Attachment): ()
	local vectorForce = vehicle.VectorForce
	vectorForce.Attachment0 = attachment
	-- World axes keep lift pointing up while the rig pitches and rolls.
	vectorForce.RelativeTo = Enum.ActuatorRelativeTo.World
	vectorForce.ApplyAtCenterOfMass = true -- Lift at the center avoids torque.
	vectorForce.Force = Vector3.zero

	local align = vehicle.Align
	align.Attachment0 = attachment
	-- Seed the goal from the live pose so taking over does not snap the rig.
	align.CFrame = attachment.WorldCFrame.Rotation
	align.AlignType = Enum.AlignType.AllAxes
	align.Mode = Enum.OrientationAlignmentMode.OneAttachment
end

local function restoreConstraints(vehicle: VehicleController): ()
	local align = vehicle.Align
	align.CFrame = vehicle.OriginalAlignCFrame
	align.AlignType = vehicle._originalAlignType
	align.Mode = vehicle.OriginalAlignMode
	align.Attachment0 = vehicle.OriginalAlignAttachment

	local vectorForce = vehicle.VectorForce
	vectorForce.Force = vehicle.OriginalForce
	vectorForce.Attachment0 = vehicle.OriginalForceAttachment
	vectorForce.RelativeTo = vehicle.OriginalForceRelativeTo
	vectorForce.ApplyAtCenterOfMass = vehicle.OriginalForceAtCenter
	vehicle.Wheel.CustomPhysicalProperties = vehicle.OriginalWheelProperties :: PhysicalProperties
end

local function removeEffects(vehicle: VehicleController): ()
	-- An owned label still needs cleanup if it has moved to another GUI.
	for _, visual in ipairs(vehicle._displays.owned) do
		visual:Destroy()
	end

	-- A light supplied by the place must keep its original settings for reuse.
	local headlights = vehicle.Headlights
	if vehicle.OwnsHeadlights then
		headlights:Destroy()
		return
	end

	headlights.Enabled = vehicle.OriginalHeadlightState
	headlights.Range = vehicle.OriginalHeadlightRange
end

local function disconnect(connection: RBXScriptConnection?): ()
	if connection then
		connection:Disconnect()
	end
end

local function destroyVehicle(vehicle: VehicleController): ()
	-- A collision, seat exit, or the caller can all end the same session.
	if vehicle.Destroyed then
		return
	end

	vehicle.Destroyed = true
	-- Stop callbacks before the borrowed camera and rig settings go back.
	if vehicle._renderBound then
		RunService:UnbindFromRenderStep(vehicle.RenderName)
	end
	disconnect(vehicle._seatConnection)
	disconnect(vehicle._simulationConnection)
	disconnect(vehicle.TouchConnection)
	disconnect(vehicle.InputConnection)

	releaseCamera(vehicle)
	removeEffects(vehicle)
	restoreConstraints(vehicle)
	if activeVehicle == vehicle then
		activeVehicle = nil
	end
end

local function onTouched(vehicle: VehicleController, hit: BasePart): ()
	-- Trigger parts fire touch events even when they cannot stop the wheel.
	if vehicle.Destroyed or not hit.CanCollide or vehicle.Seat.Occupant ~= vehicle.Humanoid then
		return
	end

	local now = os.clock()
	-- One contact can fire Touched repeatedly, so rate-limit damage per ride.
	if now - vehicle.LastImpactAt < IMPACT_COOLDOWN then
		return
	end

	-- Contacts inside the rider and vehicle assembly are part of normal motion.
	if hit:IsDescendantOf(vehicle.Character) or hit:IsDescendantOf(vehicle.Vehicle) then
		return
	end

	-- Relative velocity accounts for collisions with another moving assembly.
	local relativeVelocity = vehicle.MonoRoot.AssemblyLinearVelocity - hit.AssemblyLinearVelocity
	local impactSpeed = relativeVelocity.Magnitude
	if impactSpeed < IMPACT_SPEED then
		return
	end

	vehicle.LastImpactAt = now
	-- Convert relative speed to damage while keeping durability at least zero.
	vehicle.Durability = math.max(0, vehicle.Durability - impactSpeed / 10)
	if vehicle.Durability == 0 then
		vehicle:destroy()
	end
end

local function onInputBegan(vehicle: VehicleController, input: InputObject, processed: boolean): ()
	-- Respect GUI input ownership and only accept keys from the seated rider.
	if processed or vehicle.Destroyed or vehicle.Seat.Occupant ~= vehicle.Humanoid then
		return
	end

	local keyCode = input.KeyCode
	local toggles = vehicle.Toggle
	local horn = vehicle.Horn
	if keyCode == Enum.KeyCode.F then
		vehicle.Headlights.Enabled = not vehicle.Headlights.Enabled
	elseif keyCode == Enum.KeyCode.H and horn and not horn.IsPlaying then
		horn:Play()
	elseif keyCode == Enum.KeyCode.Q or keyCode == Enum.KeyCode.E then
		toggles.IndicatorLeft = keyCode == Enum.KeyCode.Q and not toggles.IndicatorLeft
		toggles.IndicatorRight = keyCode == Enum.KeyCode.E and not toggles.IndicatorRight
		-- Apply the new signal on the next update, even midway through a blink.
		vehicle.NextIndicatorToggle = 0
	end
end

local function onSimulationStep(vehicle: VehicleController, deltaTime: number): ()
	if vehicle.Destroyed then
		return
	end

	local root = vehicle.MonoRoot
	if
		vehicle.Seat.Occupant ~= vehicle.Humanoid
		or root.Parent ~= vehicle.Vehicle
		or vehicle.Wheel.Parent ~= vehicle.Vehicle
		or vehicle.Seat.Parent ~= vehicle.Vehicle
		or not vehicle.Vehicle:IsDescendantOf(Workspace)
	then
		vehicle:destroy()
		return
	end

	-- Share the same speed sample with the probes, speedometer, and camera.
	local rootFrame = root.CFrame
	local velocity = root.AssemblyLinearVelocity
	local speed = velocity.Magnitude
	local throttle = vehicle.Seat.ThrottleFloat
	vehicle.LinearVelocity = velocity
	vehicle._visualSpeed = speed

	-- Climbing state determines whether driving keeps vertical velocity.
	local surfaceNormal = updateSurface(vehicle, rootFrame, throttle, speed)
	updateOrientation(vehicle, rootFrame, surfaceNormal, deltaTime)
	updateMovement(vehicle, rootFrame.LookVector, throttle, deltaTime)

	updateDisplays(vehicle, speed)
end

local function getRider(character: Model, monowheel: Model): (Humanoid, VehicleSeat)
	assert(RunService:IsClient(), "CreateVehicle must run on the client")
	local player = Players.LocalPlayer
	assert(player and player.Character == character, "Use the local player's character")
	assert(monowheel:IsDescendantOf(Workspace), "Monowheel must be in Workspace")

	local humanoid = character:FindFirstChildOfClass("Humanoid")
	local seat = monowheel:FindFirstChildOfClass("VehicleSeat")
	assert(humanoid, "Character needs a Humanoid")
	assert(seat and seat.Occupant == humanoid, "Sit in the monowheel VehicleSeat first")
	return humanoid, seat
end

local function createController(
	character: Model,
	monowheel: Model,
	featuresEnabled: boolean
): (VehicleController, Attachment)
	local humanoid, seat = getRider(character, monowheel)
	local root = monowheel:FindFirstChild("Root")
	assert(root and root:IsA("BasePart"), "Monowheel needs a Root part")
	assert(not root.Anchored, "Monowheel Root must be unanchored")
	assert(root.AssemblyMass < math.huge, "Monowheel Root is joined to an anchored assembly")
	assert(root.CanTouch, "Monowheel Root needs CanTouch enabled for impact detection")
	local wheel = monowheel:FindFirstChild("Wheel")
	assert(wheel and wheel:IsA("BasePart"), "Monowheel needs a Wheel part")
	local attachment = root:FindFirstChild("MainAttachment")
	assert(attachment and attachment:IsA("Attachment"), "Root needs MainAttachment")
	local align = attachment:FindFirstChildOfClass("AlignOrientation")
	local vectorForce = attachment:FindFirstChildOfClass("VectorForce")
	assert(align and vectorForce, "MainAttachment needs AlignOrientation and VectorForce")

	local previousVehicle = activeVehicle
	if previousVehicle then
		local duplicate = previousVehicle.Seat == seat and previousVehicle.Humanoid == humanoid
		assert(not duplicate, "This VehicleSeat already has a controller")
		-- Release the old ride before taking the new rig's state snapshot.
		previousVehicle:destroy()
	end

	local existingHeadlights = root:FindFirstChildOfClass("SpotLight")
	local headlights = existingHeadlights or Instance.new("SpotLight")
	local horn = root:FindFirstChild("Horn")
	local speedometerLabel, indicators, displays = createDisplays(root)

	-- Each ride gets a unique binding because render steps are keyed by name.
	nextVehicleId += 1
	return {
		Character = character,
		Vehicle = monowheel,
		Humanoid = humanoid,
		Seat = seat,
		MonoRoot = root,
		Wheel = wheel,
		Align = align,
		VectorForce = vectorForce,
		Params = createRaycastParams(character, monowheel),
		Toggle = {
			Camera = featuresEnabled,
			Movement = featuresEnabled,
			ClimbWalls = featuresEnabled,
			Boost = featuresEnabled,
			IndicatorLeft = false,
			IndicatorRight = false,
		},
		Speed = DEFAULT_SPEED,
		LinearVelocity = Vector3.zero,
		Fuel = MAX_FUEL,
		Durability = MAX_DURABILITY,
		LastImpactAt = -math.huge,
		Climbing = false,
		-- Capture the rig state so each ride can return it to the place.
		OriginalWheelProperties = wheel.CustomPhysicalProperties,
		OriginalAlignCFrame = align.CFrame,
		OriginalAlignMode = align.Mode,
		OriginalAlignAttachment = align.Attachment0,
		OriginalForce = vectorForce.Force,
		OriginalForceAttachment = vectorForce.Attachment0,
		OriginalForceRelativeTo = vectorForce.RelativeTo,
		OriginalForceAtCenter = vectorForce.ApplyAtCenterOfMass,
		Headlights = headlights,
		OwnsHeadlights = existingHeadlights == nil,
		OriginalHeadlightState = headlights.Enabled,
		OriginalHeadlightRange = headlights.Range,
		Horn = if horn and horn:IsA("Sound") then horn else nil,
		SpeedUI = speedometerLabel,
		NextUIUpdate = os.clock() + SPEEDOMETER_INTERVAL,
		IndicatorGui = indicators,
		NextIndicatorToggle = 0,
		RenderName = "MonowheelUpdate_" .. nextVehicleId,
		Destroyed = false,
		destroy = destroyVehicle,
		Destroy = destroyVehicle,
		_displays = displays,
		_slideProperties = createSlideProperties(wheel),
		_originalAlignType = align.AlignType,
		_visualSpeed = root.AssemblyLinearVelocity.Magnitude,
		_renderBound = false,
	}, attachment
end

local function bindController(vehicle: VehicleController): ()
	vehicle.TouchConnection = vehicle.MonoRoot.Touched:Connect(function(hit: BasePart): ()
		onTouched(vehicle, hit)
	end)
	vehicle.InputConnection = UserInputService.InputBegan:Connect(
		function(input: InputObject, gameProcessed: boolean): ()
			onInputBegan(vehicle, input, gameProcessed)
		end
	)

	-- Apply velocities and constraint goals before the solver runs.
	local simulation = RunService.PreSimulation
	vehicle._simulationConnection = simulation:Connect(function(deltaTime: number): ()
		onSimulationStep(vehicle, deltaTime)
	end)
	local occupantChanged = vehicle.Seat:GetPropertyChangedSignal("Occupant")
	vehicle._seatConnection = occupantChanged:Connect(function(): ()
		if vehicle.Seat.Occupant ~= vehicle.Humanoid then
			vehicle:destroy()
		end
	end)
	local priority = Enum.RenderPriority.Camera.Value
	RunService:BindToRenderStep(vehicle.RenderName, priority, function(deltaTime: number): ()
		updateCamera(vehicle, deltaTime)
	end)
	vehicle._renderBound = true
end

local function startRide(vehicle: VehicleController, attachment: Attachment): VehicleController
	configureConstraints(vehicle, attachment)
	vehicle.Headlights.Enabled = false
	vehicle.Headlights.Range = HEADLIGHT_RANGE
	if vehicle.OwnsHeadlights then
		vehicle.Headlights.Parent = vehicle.MonoRoot
	end
	vehicle._displays.speedometer.Parent = vehicle.Vehicle
	vehicle._displays.indicators.Parent = vehicle.MonoRoot

	bindController(vehicle)
	if vehicle.Seat.Occupant ~= vehicle.Humanoid then
		vehicle:destroy()
		return vehicle
	end
	claimCamera(vehicle)
	return vehicle
end

local VehicleHandler = {}

--[[
	Start from a LocalScript after the rider is seated and owns the assembly's
	network simulation. This session borrows the camera and rig constraints
	and returns their settings on exit.
]]
function VehicleHandler.createVehicle(
	character: Model,
	monowheel: Model,
	enableAll: boolean?
): VehicleController
	local vehicle, attachment = createController(character, monowheel, enableAll ~= false)
	activeVehicle = vehicle

	-- A binding error must release any settings the session has borrowed.
	local started, result = pcall(startRide, vehicle, attachment)
	if not started then
		destroyVehicle(vehicle)
		error(result, 0)
	end

	return result
end

-- Alias for LocalScripts that call the original factory name.
VehicleHandler.CreateVehicle = VehicleHandler.createVehicle

return VehicleHandler
