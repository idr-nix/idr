{-# LANGUAGE OverloadedStrings #-}

-- The shared value ca of a service that issues certificates:
--
-- > {"generation": 3,
-- >  "certificates": ["<N>", "<C>", "<B>"],
-- >  "limits": [["valkey.internal", "cache.internal"], ["valkey.internal"], null],
-- >  "keys": ["<N's key, encrypted with the passphrase>"],
-- >  "cross": [{"certificate": "<N signed by B>", "signer": 2},
-- >            {"certificate": "<C signed by B>", "signer": 2}]}
--
-- The CAs that applications trust, the current one first; its key, encrypted
-- with each passphrase that opened it; and for each CA but the oldest, its
-- cross-certificate, signed by the older CA at position signer. generation
-- grows with each new CA. limits has, for each CA, the names that it may sign
-- for, or null when it may sign for any, as do the CAs that it has none for.
-- The format only grows: fields that this release
-- does not know stay as they are when it writes the value again.
module IDR.Mesh.CA.Value
  ( CaValue,
    generation,
    top,
    cas,
    keys,
    limitOf,
    limits,
    lineage,
    crossAt,
    parseValue,
    renderValue,
    first,
    rotated,
    pruned,
    rekeyed,
  )
where

import Control.Monad (when)
import Data.Aeson
import Data.Aeson.KeyMap qualified as KeyMap
import Data.Aeson.Types (Parser, parseMaybe)
import Data.Text (Text)
import IDR.Common.Certificate (Certificate, parsePem, pem)
import MAlonzo.Code.IDR.Mesh.CA.Foreign qualified as Kernel

data CaValue = CaValue
  { generation :: Integer,
    -- The current CA.
    top :: Certificate,
    older :: [Certificate],
    keys :: [Text],
    -- One for each CA but the oldest.
    cross :: [Link],
    -- For each CA, the current one first, the names that it may sign for; any
    -- without.
    limits :: [Maybe [Text]],
    -- The fields of the object as it was read.
    object' :: Object
  }

-- A CA's cross-certificate, with its signer's position and the fields of
-- its object as it was read.
data Link = Link {crossed :: Certificate, signerAt :: Integer, linkObject :: Object}

-- The names that the current CA may sign for; any without.
limitOf :: CaValue -> Maybe [Text]
limitOf value = case limits value of
  l : _ -> l
  [] -> Nothing

-- The CAs that applications trust, the current one first.
cas :: CaValue -> [Certificate]
cas value = top value : older value

-- Each CA's signer but the oldest's, counted from the CA after it, as the
-- kernel takes it.
lineage :: CaValue -> [Integer]
lineage value = [signerAt l - position - 1 | (position, l) <- zip [0 ..] (cross value)]

-- The cross-certificate of the CA at a position in a chain, which the kernel
-- proves exists.
crossAt :: CaValue -> Integer -> Certificate
crossAt value position = crossed (cross value !! fromInteger position)

-- A value with listed CAs, a cross-certificate for each but the oldest and
-- each signer older than its CA; Nothing for any other.
parseValue :: Value -> Maybe CaValue
parseValue = parseMaybe $ withObject "ca" $ \o -> do
  generation' <- o .:? "generation" .!= 0
  when (generation' < 0) $ fail "a negative generation"
  listed <- traverse certificate =<< o .: "certificates"
  (current, rest) <- case listed of
    c : cs -> pure (c, cs)
    [] -> fail "no CA"
  keys' <- o .:? "keys" .!= []
  cross' <- traverse link =<< o .:? "cross" .!= []
  limits' <- o .:? "limits" .!= []
  let value = CaValue generation' current rest keys' cross' (take (length listed) (limits' ++ repeat Nothing)) o
      ordered = and [position < signerAt l | (position, l) <- zip [0 :: Integer ..] cross']
  if length cross' /= length rest || not ordered || not (Kernel.valid (lineage value))
    then fail "not a lineage of CAs"
    else pure value
  where
    certificate :: Value -> Parser Certificate
    certificate = withText "certificate" (either fail pure . parsePem)
    link = withObject "cross-certificate" $ \o -> Link <$> (o .: "certificate" >>= certificate) <*> o .: "signer" <*> pure o

renderValue :: CaValue -> Value
renderValue value =
  Object $
    KeyMap.union
      ( KeyMap.fromList
          [ ("generation", toJSON (generation value)),
            ("certificates", toJSON (map pem (cas value))),
            ("keys", toJSON (keys value)),
            ("limits", toJSON (limits value)),
            ("cross", toJSON [Object (KeyMap.union (KeyMap.fromList ["certificate" .= pem (crossed l), "signer" .= signerAt l]) (linkObject l)) | l <- cross value])
          ]
      )
      (object' value)

-- The first value of a service: one CA, its key sealed, and the names that it
-- may sign for.
first :: Certificate -> Text -> Maybe [Text] -> CaValue
first ca key names' = CaValue 1 ca [] [key] [] [names'] KeyMap.empty

-- A new current CA, its key sealed, and its cross-certificate by the CA at
-- the signer's position, which the kernel chose.
rotated :: CaValue -> Certificate -> Text -> Maybe [Text] -> Certificate -> Integer -> CaValue
rotated value ca key names' crossCertificate signer =
  value
    { generation = generation value + 1,
      top = ca,
      older = cas value,
      keys = [key],
      limits = names' : limits value,
      -- The kernel's lineage, with each signer by its position.
      cross =
        [ l {signerAt = position + 1 + relative}
        | (position, (l, relative)) <- zip [0 ..] (zip (Link crossCertificate 0 KeyMap.empty : cross value) (Kernel.extend (lineage value) signer))
        ]
    }

-- Only the current CA, which every reporting instance relies on.
pruned :: CaValue -> CaValue
pruned value = value {older = [], cross = [], limits = take 1 (limits value)}

-- The current CA's key, sealed again.
rekeyed :: CaValue -> Text -> CaValue
rekeyed value key = value {keys = keys value ++ [key]}
