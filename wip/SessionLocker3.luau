-- @SLTODO Now that we have the callback-less API (apart from a couple minor
-- things) how much stuff can we remove?

-- @SLTODO Have an API for triggering a command to be processed in an async way
-- (since actual processing happens on heartbeat for simple API)?

-- .LockerNew (): Locker
-- |
-- |   user defined config (optional)
-- | Locker.SessionExpiry           : number
-- | Locker.SessionMaintainPeriod   : number
-- | Locker.RequestRetryCooldownMin : number
-- | Locker.RequestRetryCooldownMax : number
-- | Locker.CanAcquireReadOnlyData  : boolean
-- | Locker.Context                 : any user data
-- |
-- |   user defined callbacks
-- | Locker.TransformSaveData  = ()?
-- | Locker.MigrateOldToLocker = ()?
-- | Locker.LogUserError       = ()?
-- |
-- |   exposed api
-- | Locker:Derive             (): Locker
-- | Locker:Init               ()
-- | Locker:Update             (TimeNow, UpdateOutcome): UpdateOutcome
-- | Locker:MarkShouldAcquire  (Id?)
-- | Locker:MarkShouldRelease  (Id?)
-- | Locker:MarkShouldSteal    (Id?, ShouldSteal, SilenceWarning?)
-- | Locker:MarkShouldSaveNow  ()
-- | Locker:MarkDeleted        ()
-- | Locker:GetPendingCommands (): {Command}
-- | Locker:TryProcessCommand  (Command)
-- | Locker:WhenSaved          (Callback, SaveGen?): OutcomeConnection
-- | Locker:YieldUntilSaved    (SaveGen?): boolean
-- | Locker.SaveGen          : number
-- | Locker.SaveGenAcquired  : number
-- | Locker.SaveGenCommitted : number
-- | Locker.IsMounted        : boolean
-- | Locker.State            : string (type LifecycleEvent)
-- | Locker.IsIdling         : boolean
-- | Locker.IsAcquiring      : boolean
-- | Locker.IsReadOnly       : boolean
-- | Locker.IsRejected       : boolean
-- | Locker.IsAvailable      : boolean
-- | Locker.IsDeleted        : boolean
--
-- (new stuff)
-- | Locker:UnhandledOutcome(Outcome)
-- | Locker:WhenDirty          (Callback): OutcomeConnection
-- | Locker:YieldUntilDirty    (): boolean
--
-- UpdateOutcome.Status =
-- | (signals)
-- | "done"
-- | "signal_mounted"
-- | "signal_unmounted"
-- | "error"
-- |
-- | (tasks)
-- | "task_export_data"
-- | "task_import_data"
-- | "task_update_async"
-- | "task_process_command"
-- UpdateOutcome. (various other input & output fields)

--
-- MARK: Example code
--
---[==[

-- Define save data format & migrators
local MigrationSteward = SessionLocker.MigrationStewardNew()

type SaveDataV1 = {
	Version: {number};
	PurchaseHistory: {string};
	ProductCredit: {[number]: number};

	Coins: number;
}
MigrationSteward:AddMigratorFor(1, function(Data)
	local DataV2 = Data :: SaveDataV2
	DataV2.Version = {2}
	DataV2.Diamonds = 0
	return true
end)

type SaveDataV2 = {
	Version: {number};
	PurchaseHistory: {string};
	ProductCredit: {[number]: number};

	Coins: number;
	Diamonds: number;
}
MigrationSteward:AddMigratorFor(2, function(Data)
	return true
end)

type SaveData = SaveDataV2
local DefaultSaveData: SaveData = {
	Version = {2};
	PurchaseHistory = {};
	ProductCredit = {};

	Coins = 0;
	Diamonds = 0; -- Added in version 2.
}
MigrationSteward:Validate(DefaultSaveData.Version)

-- Define types.
type LockerContext = {
	UserId: number;
	PlayerStates: {PlayerState};
	SaveDataSource: "offline" | "readonly" | "session";
	SaveDataCanSave: boolean;
	SaveData: SaveData;
}
type Locker = SessionLocker.Locker<LockerContext>
type PlayerState = {
	Player: Player;
	Locker: Locker;
}

-- Define server state (as a sealed table)
local State = (function() return {

	PlayerState_ByPlayer = {} :: {[Player]: PlayerState};
	Locker_ByUserId = {} :: {[number]: Locker};
	CommandSender = SessionLocker.CommandSenderNew();
	ProductProcessor = SessionLocker.ProductProcessorNew();

} end)();

-- Define template for locker.
local LockerTemplate = SessionLocker.LockerNew() :: Locker

function LockerTemplate.TransformSaveData(Locker, Context, SaveData)
	return MigrationSteward:CanMigrate(SaveData), SaveData
end

local DataStore = game:GetService("DataStoreService"):GetDataStore("PlayerData")
local Players = game:GetService("Players")
local LogService = game:GetService("LogService")

-- MARK: > Async Loop
local function LockerLoop(Locker)
	local Context = Locker.Context
	local Outcome
	while true do
		Outcome = Locker:Update(tick(), Outcome)
		if Outcome.Status == "done" then
			if Locker.State == "state_idling" then
				State.Locker_ByUserId[Context.UserId] = nil
				Locker:MarkDeleted()
				break
			else
				-- This way of handling yielding is a bit difficult.
				Locker:YieldUntilDirty()
			end

		elseif Outcome.Status == "unmounted" then
			-- @ApplyDelta Here, we could also theoretically get a delta from the last
			-- saved data table (not officially implemented as an API yet tho), and
			-- then apply that delta to the offline save data. So unsaved changes
			-- persist... but, eh.
			if Context.SaveDataSource ~= "offline" then
				Context.SaveDataSource = "offline"
				Context.SaveDataCanSave = false
				Context.SaveData = SessionLocker.TableDeepCopy(DefaultSaveData)
			end
	
		elseif Outcome.Status == "mounted" then
			-- input: Outcome.MountedData
			local SaveData = Outcome.MountedData

			-- Optional: Merge offline save data into the new online save data.
			if Context.SaveDataSource == "offline" then
				SaveData.Coins += Context.SaveData.Coins
				SaveData.Diamonds += Context.SaveData.Diamonds
				
			-- Optional: apply delta of "locally modified readonly data" minus
			-- "original readonly data" to the newly loaded save data, whatever it
			-- is.
			elseif Context.SaveDataSource == "readonly" then
				SaveData.Coins +=
					Context.SaveData.Coins - Context.OriginalReadOnlySaveData.Coins
				SaveData.Diamonds +=
					Context.SaveData.Diamonds - Context.OriginalReadOnlySaveData.Diamonds
			end

			Context.SaveDataSource = if Locker.IsReadOnly then "readonly" else "session"
			Context.SaveDataCanSave = not Locker.IsReadOnly
			Context.SaveData = SaveData

		elseif Outcome.Status == "get_writable_copy" then
			-- input: Outcome.WritableData: any?
			local Copy = SessionLocker.TableDeepCopy(Context.SaveData)
			if not MigrationSteward:TryRegress(Copy) then
				LogService:Error("Failed to regress save data, starting from version {VersionMajor}", {
					VersionMajor = Context.Version[1];
					Version = Context.Version;
				})
			end
			Outcome.WritableData = Copy

		elseif Outcome.Status == "try_import" then
			-- input: Outcome.ForeignData: any?
			-- output: Outcome.ImportedData: any?
			if MigrationSteward:TryMigrate(Outcome.ForeignData) then
				Outcome.ImportedData = Outcome.ForeignData
			end
		
		elseif Outcome.State == "pcall_update_async" then
			-- input: Outcome.TransformKind: "acquisition" | "session"
			-- input: Outcome.TransformAttemptCount: number (first attempt = 1)
			-- output: Outcome.TransformSuccess: bool?
			Outcome.TransformResult = Locker:CallUpdateAsync(
				Outcome, DataStore, tostring(Context.UserId))

		elseif Outcome.State == "process_command" then
			-- input: Outcome.Command: Command
			-- output: Outcome.Succeeded: bool?
			if Outcome.Command.Op == "always_succeed" then
				Outcome.Succeeded = true
			elseif Outcome.Command.Op == "always_fail" then
				-- We don't actually need to do anything, failure is default
				-- outcome.
			end

		elseif Locker:UnhandledOutcome(Outcome) then
			break
		end
	end
end

-- MARK: > Polling
-- Or, an immediate-mode update instead.
game:GetService("RunService").PostSimulation:Connect(function()
	local TimeNow = tick()
	for _, Locker in State.Locker_ByUserId do
		local Context = Locker.Context
		local Outcome
		while true do
			Outcome = Locker:Update(TimeNow, Outcome)
			-- Locker has nothing more to do this frame. Either there was an
			-- incomplete task that the user suspended (alternatively, they could
			-- have just broken the loop themselves), or there are simply no more
			-- actions that need doing right now.
			if Outcome.Status == "done" then
				-- If Locker is in the idle state, it's safe to delete, since nobody
				-- is trying to use it. We also guarantee that a locker in the idle
				-- state does not have any tasks. The idle state is completely empty
				-- of tasks.
				if Locker.State == "state_idling" then
					State.Locker_ByUserId[Context.UserId] = nil
					Locker:MarkDeleted()
					break
				-- Otherwise, the locker is still being used. So we maintain it.
				else
					break
				end

			elseif Outcome.Status == "signal_unmounted" then
				-- @ApplyDelta Here, we could also theoretically get a delta from the last
				-- saved data table (not officially implemented as an API yet tho), and
				-- then apply that delta to the offline save data. So unsaved changes
				-- persist... but, eh.
				if Context.SaveDataSource ~= "offline" then
					Context.SaveDataSource = "offline"
					Context.SaveDataCanSave = false
					Context.SaveData = SessionLocker.TableDeepCopy(DefaultSaveData)
				end
		
			elseif Outcome.Status == "signal_mounted" then
				-- input: Outcome.MountedData
				local SaveData = Outcome.MountedData

				-- Optional: Merge offline save data into the new online save data.
				if Context.SaveDataSource == "offline" then
					SaveData.Coins += Context.SaveData.Coins
					SaveData.Diamonds += Context.SaveData.Diamonds
					
				-- Optional: apply delta of "locally modified readonly data" minus
				-- "original readonly data" to the newly loaded save data, whatever it
				-- is.
				elseif Context.SaveDataSource == "readonly" then
					SaveData.Coins +=
						Context.SaveData.Coins - Context.OriginalReadOnlySaveData.Coins
					SaveData.Diamonds +=
						Context.SaveData.Diamonds - Context.OriginalReadOnlySaveData.Diamonds
				end

				Context.SaveDataSource = if Locker.IsReadOnly then "readonly" else "session"
				Context.SaveDataCanSave = not Locker.IsReadOnly
				Context.SaveData = SaveData

			elseif Outcome.Status == "task_export_data" then
				-- input: Outcome.ExportedData: any?
				local Copy = SessionLocker.TableDeepCopy(Context.SaveData)
				if not MigrationSteward:TryRegress(Copy) then
					LogService:Error("Failed to regress save data, starting from version {VersionMajor}", {
						VersionMajor = Context.Version[1];
						Version = Context.Version;
					})
				end
				Outcome.ExportedData = Copy

			elseif Outcome.Status == "task_import_data" then
				-- input: Outcome.ForeignData: any?
				-- output: Outcome.ImportedData: any?
				if MigrationSteward:TryMigrate(Outcome.ForeignData) then
					Outcome.ImportedData = Outcome.ForeignData
				end
			
			elseif Outcome.Status == "task_update_async" then
				-- input: Outcome.TransformId: number (identifies different transform attempts.)
				-- input: Outcome.TransformKind: "acquisition" | "session"
				-- input: Outcome.TransformAttemptCount: number (first attempt = 1)
				-- output: Outcome.TransformSuccess: bool?
				Outcome.TransformResult = Locker:UpdateAsyncImmediateMode(
					Outcome, DataStore, tostring(Context.UserId))

			elseif Outcome.Status == "task_process_command" then
				-- input: Outcome.Command: Command
				-- output: Outcome.Succeeded: bool?
				if Outcome.Command.Op == "always_succeed" then
					Outcome.Succeeded = true
				elseif Outcome.Command.Op == "always_fail" then
					-- We don't actually need to do anything, failure is default
					-- outcome.
				end

			elseif Locker:UnhandledOutcome(Outcome) then
				break
			end
		end
	end
end)

-- MARK: > Player management
-- Manage player lifetimes.
local function PlayerRemoving(Player)
	local PlayerState = State.PlayerState_ByPlayer[Player]
	if PlayerState then
		PlayerState.Locker:MarkShouldRelease(PlayerState)
		local Array = PlayerState.Locker.Context.PlayerStates
		local Index = table.find(Array, PlayerState)
		if Index then
			table.remove(Array, Index)
		end
	end
end
local function PlayerAdded(Player)
	local PlayerState = {}
	State.PlayerState_ByPlayer[Player] = PlayerState
	PlayerState.Player = Player
	-- We can reuse a Locker if it already exists.
	if State.Locker_ByUserId[Player.UserId] then
		local Locker = State.Locker_ByUserId[Player.UserId]
		PlayerState.Locker = Locker
		table.insert(Locker.Context.PlayerStates, PlayerState)
	else
		local Locker = LockerTemplate:Derive()
		State.Locker_ByUserId[Player.UserId] = Locker
		Locker.Key = tostring(Player.UserId)
		Locker.AssociatedUserIds = {Player.UserId}
		Locker.Context = {
			UserId = Player.UserId;
			PlayerStates = {PlayerState};
			SaveDataWasOnline = false;
			SaveDataCanSave = false;
			SaveData = SessionLocker.TableDeepCopy(DefaultSaveData);
		}
		Locker:Init()
		PlayerState.Locker = Locker
		task.spawn(LockerLoop, Locker)
	end
	PlayerState.Locker:MarkShouldAcquire(PlayerState)
end
Players.PlayerRemoving:Connect(PlayerRemoving)
Players.PlayerAdded:Connect(PlayerAdded)
for _, Player in Players:GetPlayers() do
	task.spawn(PlayerAdded, Player)
end

-- Prevent server from shutting down while things are still happening.
game:BindToClose(function()
	while
		(next(State.Locker_ByUserId) ~= nil) or
		(not State.CommandSender:ServerShutdownOk()) or
		(not State.ProductProcessor:ServerShutdownOk())
	do
		task.wait()
	end
end)

--]==]