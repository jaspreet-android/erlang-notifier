-module(otp_app_example).

-export([send_notification/3]).

send_notification(DeviceToken, Title, Body) ->
    Payload = #{
        <<"tokens">> => [
            #{
                <<"token">> => DeviceToken,
                <<"provider">> => <<"fcm">>,
                <<"platform">> => <<"android">>
            }
        ],
        <<"notification">> => #{
            <<"title">> => Title,
            <<"body">> => Body
        }
    },
    case notifier_event:parse(Payload) of
        {ok, Event} ->
            notifier_dispatch:submit_sync(Event);
        {error, _Reason} = Err ->
            Err
    end.
