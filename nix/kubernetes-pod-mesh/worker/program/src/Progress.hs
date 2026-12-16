{-# LANGUAGE OverloadedRecordDot #-}
{-# LANGUAGE OverloadedStrings #-}

-- What each container of a Pod holds of a credential or CA bundle that
-- changes while it runs. It survives restarts of the manager, so that a
-- signal is not repeated, but a verified result does not.
module Progress where

import Data.Aeson
import Data.List (intersect)
import Data.Map.Strict (Map)
import Data.Map.Strict qualified as Map
import Data.Maybe (isNothing)
import Data.Text (Text)
import GHC.Generics (Generic)

data PodState = PodState
  { sandbox :: Text,
    -- The first address in that sandbox.
    address :: Maybe Text,
    items :: Map Text Item
  }
  deriving (Eq, Show, Generic)

instance FromJSON PodState

instance ToJSON PodState

emptyState :: PodState
emptyState = PodState "" Nothing Map.empty

-- A generation can come back after another one, so each change of the files
-- gets a number of its own.
data Item = Item
  { generation :: Text,
    epoch :: Int,
    -- Fingerprints of a CA bundle's certificates, none for a credential.
    certificates :: [Text],
    attempt :: Text,
    containers :: Map Text Seen
  }
  deriving (Eq, Show, Generic)

instance FromJSON Item

instance ToJSON Item

data Seen = Seen
  { name :: Text,
    started :: Text,
    startedEpoch :: Int,
    -- Certificates in every bundle that the container may have read.
    trusted :: [Text],
    signalled :: Maybe Int,
    result :: Maybe (Int, Outcome)
  }
  deriving (Eq, Show, Generic)

instance FromJSON Seen

instance ToJSON Seen

data Outcome = Running | Notified | Verified | Failed deriving (Eq, Ord, Show, Generic)

instance FromJSON Outcome

instance ToJSON Outcome

-- A check that another process ran says nothing about now.
afterRestart :: PodState -> PodState
afterRestart s = s {items = Map.map (\i -> i {containers = Map.map again i.containers}) s.items}
  where
    again c = case c.result of
      Just (_, outcome) | outcome `elem` [Running, Verified] -> c {result = Nothing}
      _ -> c

changed :: Text -> [Text] -> Maybe Item -> Item
changed generation certificates = \case
  Nothing -> Item generation 1 certificates "" Map.empty
  Just old -> old {generation = generation, epoch = old.epoch + 1, certificates = certificates, containers = Map.map (\c -> c {trusted = c.trusted `intersect` certificates}) old.containers}

-- Containers that started since the last look did so with the current files.
observe :: [(Text, Text)] -> Item -> Item
observe live item = item {containers = Map.fromList [(ident, Map.findWithDefault (fresh name) ident item.containers) | (ident, name) <- live]}
  where
    fresh name = Seen name item.generation item.epoch item.certificates Nothing Nothing

-- Containers that appeared while the files changed may have read either
-- version, so they count as readers of the earlier one.
observeAcross :: Maybe Item -> [(Text, Text)] -> Item -> Item
observeAcross earlier live item = item {containers = foldr add item.containers live}
  where
    add (ident, name) known
      | Map.member ident known = known
      | otherwise = Map.insert ident (maybe (Seen name "" 0 [] Nothing Nothing) (\old -> Seen name old.generation old.epoch (old.certificates `intersect` item.certificates) Nothing Nothing) earlier) known

-- Whether a container needs nothing further for the current files. A bundle
-- that only lost certificates leaves every reader with enough.
settled :: Item -> Seen -> Bool
settled item c
  | not (null item.certificates) = all (`elem` c.trusted) item.certificates
  | otherwise = c.startedEpoch == item.epoch

outcome :: Item -> Seen -> Maybe Outcome
outcome item c = case c.result of
  Just (epoch, found) | epoch == item.epoch -> Just found
  _ -> Nothing

-- The least advanced container speaks for the credential.
summary :: Bool -> Item -> Text
summary waiting item
  | Failed `elem` results = "Failed"
  | waiting || any isNothing (map fst pending) = "Waiting"
  | Running `elem` results = "Running"
  | Notified `elem` results = "Notified"
  | Verified `elem` results = "Verified"
  | otherwise = "Current"
  where
    pending = [(outcome item c, c) | c <- Map.elems item.containers, not (settled item c)]
    results = [r | (Just r, _) <- pending] ++ [r | c <- Map.elems item.containers, settled item c, Just r <- [outcome item c]]
