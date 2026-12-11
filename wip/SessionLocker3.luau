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
-- | "signal_done"
-- | "signal_mounted"
-- | "signal_unmounted"
-- | "error"
-- |
-- | (tasks)
-- | "task_export"
-- | "task_import"
-- | "task_update_async"
-- | "task_process_command"
-- UpdateOutcome. (various other input & output fields)

export type Outcome =
	Outcome_error &
	Outcome_signal_done &
	Outcome_signal_mounted &
	Outcome_signal_unmounted & 
	Outcome_task_export &
	Outcome_task_import &
	Outcome_task_update_async &
	Outcome_task_process_command

export type Outcome_error = {
	TaskId: number;
	Status: "error";
	-- ^^ This happens if a mistake was made.
}
export type Outcome_signal_done = {
	TaskId: number;
	Status: "signal_done";
	-- ^ This happens when the user should stop calling Locker:Update().
	DoneReason:
		| "unused"
		-- ^^ The Locker is no longer being used by anyone and doesn't have any
		-- sessions. It is safe to delete.
		| "waiting"
		-- ^^ No more work is required this frame: We may be waiting for a timer,
		-- or for an in-flight request to complete.
		| "suspended";
		-- ^^ User suspended the Locker this invocation, by setting
		-- Outcome.Suspend to true. NOTE: If the user suspended a task, then
		-- invocations of Locker:Update() will always reproduce that same task
		-- until the user stops setting Outcome.Suspend to true.
}
-- @SLTODO Do we turn unmounted & mounted into a single signal, and make the
-- user check if MountedData ~= nil, or another field if that doesn't work? I
-- think it would be best to just use plain signal_mounted and guarantee that
-- "is mounting" <=> (MountedData ~= nil).
export type Outcome_signal_mounted = {
	TaskId: number;
	Status: "signal_mounted";
	-- ^^ This happens when new data is being mounted, e.g. because the session was
	-- just acquired. If an existing data mount is being replaced (e.g. read-only
	-- data is being converted) "signal_unmounted" will always fire beforehand,
	-- so you don't need to deal with unmounting here (but you can optionally
	-- choose to do so if you are checking "signal_unmounted"'s MountingNewData
	-- field).
	MountedData: any?;
	MountedReadOnly: boolean;
	-- USER RESPONSE
	Suspend: boolean?;
}
export type Outcome_signal_unmounted = {
	TaskId: number;
	Status: "signal_unmounted";
	-- ^^ This happens when the mounted data should be unmounted, e.g. because the
	-- session was lost or released, or because it is being replaced with new
	-- data.

	MountingNewData: boolean;
	-- ^^In the case of an existing data mount being replaced with new data, if
	-- you'd prefer to unmount & mount atomically as one operation rather than as
	-- two separate operations (for performance reasons), you can ignore
	-- "signal_unmounted" signals where MountingNewData == true, and instead deal
	-- with the unmounting in the "signal_mounted".

	-- USER RESPONSE
	Suspend: boolean?;
}
export type Outcome_task_export = {
	TaskId: number;
	Status: "task_export";
	-- ^^ This happens just before the Locker attempts to save the data (e.g. it's
	-- releasing, autosaving, or maintaining the session lock). The Locker is
	-- asking the user to give it an immutable copy of the save data which is
	-- what will be written to the DataStore. This is where data compression /
	-- serialization should happen. If this returns nil, it will stop trying to
	-- save until the next time Locker:Update() is called freshly (this means
	-- this task will potentially occur every frame which is a bit spammy, but
	-- that's fine I think).
	-- USER RESPONSE
	Suspend: boolean?;
	ExportedData: any?;
}
export type Outcome_task_import = {
	TaskId: number;
	Status: "task_import";
	-- ^^ This happens just after the Locker acquires a session, before the data is
	-- mounted. The Locker is asking the user to check, migrate, or otherwise
	-- perform the work needed to initialize the data before it is mounted. If
	-- import fails (by user leaving Outcome.ImportedData as nil), the data will
	-- not be mounted, and the session lock will be released ASAP.
	ForeignData: any?;
	-- USER RESPONSE
	Suspend: boolean?;
	ImportedData: any?;
}
export type Outcome_task_update_async = {
	TaskId: number;
	Status: "task_update_async";
	-- ^^ This happens when the Locker wants to call DataStore:UpdateAsync(Key,
	-- TransformFunction). Both the DataStore and the Key are user-provided
	-- values, so don't need to include that in the values. You can just use
	-- Locker:UpdateAsyncImmediate(TaskId, DataStore, Key, TransformFunction), or
	-- if you want to customize the UpdateAsync operation itself, you can just do
	-- whatever instead.
	TransformKind: "acquisition" | "session";
	TransformAttemptCount: number;
	TransformFunction: (Data: any, DataStoreKeyInfo: DataStoreKeyInfo)->(any?, {number}?, any?);
	-- USER RESPONSE
	Suspend: boolean?;
	TransformSuccess: boolean?;
}
export type Outcome_task_process_command = {
	TaskId: number;
	Status: "task_process_command";
	-- ^^ This happens when the Locker wants to try processing a Command, e.g.
	-- because it found unprocessed commands in the save data. If the user sets
	-- CommandSuccess to true, it will be considered processed and will be
	-- deleted, otherwise, it will remain unprocessed and will be maintained.
	Command: Command;
	-- USER RESPONSE
	Suspend: boolean?;
	CommandSuccess: boolean?;
}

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
			if Outcome.Status == "signal_done" then
				-- input: Outcome.DoneReason: "unused" | "waiting" | "task_suspended"

				-- If Locker is in the idle state, it's safe to delete, since nobody
				-- is trying to use it. We also guarantee that a locker in the idle
				-- state does not have any tasks. The idle state is completely empty
				-- of tasks.
				if Outcome.DoneReason == "unused" then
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
				-- output: Outcome.ExportedData: any?
				-- output: Outcome.Suspend: boolean?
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
				-- output: Outcome.Suspend: boolean?
				if MigrationSteward:TryMigrate(Outcome.ForeignData) then
					Outcome.ImportedData = Outcome.ForeignData
				end
			
			elseif Outcome.Status == "task_update_async" then
				-- input: Outcome.TaskId: number (identifies different task generations.)
				-- input: Outcome.TransformKind: "acquisition" | "session"
				-- input: Outcome.TransformAttemptCount: number (first attempt = 1)
				-- output: Outcome.TransformSuccess: bool?
				-- output: Outcome.Suspend: boolean?
				Outcome.TransformResult = Locker:UpdateAsyncImmediateMode(
					Outcome, DataStore, tostring(Context.UserId))

			elseif Outcome.Status == "task_process_command" then
				-- input: Outcome.Command: Command
				-- output: Outcome.Succeeded: bool?
				-- output: Outcome.Suspend: boolean?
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