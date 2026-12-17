# Options that applications and gateways share.
{
  lib,
  ip,
}: let
  inherit (lib) mkOption types;
  sourceList = types.listOf (types.addCheck types.str ip.isNetwork);
in rec {
  meshId = types.strMatching "[0-9a-f]{12}";
  # Names of trunks and client groups, which appear in keys and logs.
  partyName = types.strMatching "[A-Za-z0-9_-]{1,40}";
  # The name of the secret of a client user's password or hash.
  clientSecret = app: group: user: "sip-${app}-c-" + builtins.substring 0 16 (builtins.hashString "sha256" "${group}/${user}");

  mediaEncryption = what:
    mkOption {
      type = types.addCheck (types.nonEmptyListOf (types.enum ["none" "sdes" "dtls"])) lib.allUnique;
      default = ["none"];
      example = ["sdes" "none"];
      description = ''
        Media encryption that ${what} uses, in order of preference: `"none"`
        for plain RTP, `"sdes"` for SRTP with keys in the SDP, `"dtls"` for
        DTLS-SRTP. The gateway accepts offers in any listed method, and offers the
        first itself, DTLS-SRTP to browsers; `"none"` after `"sdes"` offers SRTP that may be answered
        without encryption (OSRTP, RFC 8643). The gateway converts between the
        two sides of a call, so each uses its own methods.
      '';
    };

  codecs = what:
    mkOption {
      type = types.nullOr (types.nonEmptyListOf (types.strMatching "[A-Za-z0-9_.-]+(/[0-9]+){0,2}"));
      default = null;
      example = ["PCMA" "PCMU"];
      description = ''
        Audio codecs that ${what} takes, by their SDP names, with a clock
        rate where one name has several, as `speex/8000`. `null` takes any
        codec; for a trunk or client group, it means its application's
        `codecs`. Offers between an application and its trunk or client group
        keep the codecs that both take. When an offer has none of them, the
        gateway converts the caller's media to the called side's codecs, unless
        `idr.sip.gateway.transcoding` is off; the caller keeps a codec of its
        offer. `telephone-event` (DTMF) always remains.
      '';
    };

  t38 = what:
    mkOption {
      type = types.bool;
      default = false;
      example = true;
      description = ''
        Whether ${what} takes T.38 fax. Without it, T.38 offers reach
        ${what} as audio, and the gateway converts between T.38 and audio fax.
        T.38 is unencrypted, whatever the `mediaEncryption`.
      '';
    };

  dtmf = what:
    mkOption {
      type = types.enum ["rfc4733" "inband"];
      default = "rfc4733";
      example = "inband";
      description = ''
        How ${what} sends and takes DTMF: as RFC 4733 events
        (`telephone-event`), or only as in-band tones, which the gateway
        converts from and to the application's events. Converted calls keep
        only the codecs that the gateway converts, such as G.711, G.722 and
        Opus, and need `idr.sip.gateway.transcoding`.
      '';
    };

  pings = what:
    mkOption {
      type = types.bool;
      default = true;
      example = false;
      description = ''
        Whether the gateway sends SIP OPTIONS in each call to ${what} every 30
        seconds, and ends the call with BYE on both sides when two of them
        get no answer or 481. Turn it off for ${what} if it drops OPTIONS or
        answers them with 481 while the call goes on. Calls in which no side
        sends media for a minute, or for an hour on hold, end too, with or
        without pings.
      '';
    };

  maxCalls = what:
    mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      example = 30;
      description = ''
        Calls of ${what} at a time, in both directions, on each instance of
        the gateway; a call beyond them gets 503. Calls to
        `idr.sip.gateway.emergencyNumbers` count too, but always go through.
        `null` sets no limit.
      '';
    };

  recording = what:
    mkOption {
      type = types.bool;
      default = false;
      example = true;
      description = ''
        Whether the gateway records the audio of ${what}'s calls, in a file for
        each call with two channels: the trunk's or phone's audio in the
        first, the application's in the second. See
        `idr.sip.gateway.recordings`.
      '';
    };

  sources = {trunk}:
    mkOption {
      type =
        if trunk
        then types.either (types.enum ["auto"]) sourceList
        else sourceList;
      default = [];
      example = ["192.0.2.0/27" "2001:db8:5::/48"];
      description =
        ''
          Addresses or networks allowed to send SIP requests. The gateway
          checks the source even with valid credentials. An empty list
          disables this ${
            if trunk
            then "trunk"
            else "client group"
          }.
        ''
        + lib.optionalString trunk ''
          Use `"auto"` to match the provider's host addresses or, with
          registration, accept calls to the registered contact from any address.
        '';
    };
}
