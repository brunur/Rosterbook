--[[
  RosterBook Mail — a passive data holder, no logic of its own.

  WoW add-ons can't make network requests, so there's no way for the
  desktop app to hand data to a running game client directly. Instead the
  desktop app writes this add-on's own SavedVariables file on disk
  (`RosterbookMailDB`, bank-alt routing jobs from `mail::plan`), and WoW
  reads it back in the normal way at the next login or /reload. This
  add-on's only job is to declare that file and expose it; it is never
  written to from Lua.
]]

RosterbookMailDB = RosterbookMailDB or {}

RosterbookMail = {
  GetJobs = function() return RosterbookMailDB.jobs or {} end,
  GetGeneratedAt = function() return RosterbookMailDB.generatedAt end,
}
