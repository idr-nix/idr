-- | A client of idr's own TURN and STUN server (RFC 8656 and RFC 8489): the
-- address that the server sees for a socket, and relay addresses with
-- channels to peers. The caller chooses the server's address, the mode and the
-- credentials, and tries others when one fails with a `TurnError`.
module IDR.Connectivity.Turn
  ( Server (..),
    Mode (..),
    Username (..),
    Password (..),
    TurnError (..),
    discover,
    Allocation,
    Channel,
    withAllocation,
    refreshNow,
    pathMTU,
    relayAddress,
    bindChannel,
    channelBound,
    releaseChannel,
    send,
    receive,
    overhead,
  )
where

import IDR.Connectivity.Turn.Allocation
import IDR.Connectivity.Turn.Discovery (discover)
import IDR.Connectivity.Turn.Types
