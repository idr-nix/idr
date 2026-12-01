-- The Haskell twins of the kernel's types; see Foreign.agda.
module IDR.Agentgateway.Supervisor.Types
  ( Launch (..),
    Progress (..),
    Role (..),
    Exit (..),
  )
where

data Launch = NoLaunch | Served | Launch | Retire | Later

data Progress = Started | Abandon | Wait

data Role = Abandoned | Starting | Newest | Older

data Exit = FailService | Refuse | StopService Bool | Report | Ignore
