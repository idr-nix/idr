-- The Haskell twins of the kernel's types; see Foreign.agda.
module IDR.Envoy.Supervisor.Types
  ( Launch (..),
    Progress (..),
    Role (..),
    Exit (..),
  )
where

data Launch = NoLaunch | Served | Refused | Launch | Later

data Progress = Started | Abandon | Wait

data Role = Abandoned | Starting | Newest | Older

data Exit = Reuse | FailService | Retry | Stick | StopService Bool | Report | Ignore
