defmodule Compos.Core.SmtpServer.Prims do
  @moduledoc "The Scheme primitives of the SMTP mechanism; policy lives in Scheme."

  import Compos.Core.Prims

  @doc "Every primitive under its {name, doc} key."
  def entries do
    %{
      {"smtp-server-start!",
       "(smtp-server-start! NAME SPEC HANDLER) — start an SMTP server; HANDLER receives a message plist (from to raw peer helo server) and returns #t, a status string, (ok MSG), (error MSG), or a plist with status and body."} =>
        fn [name, spec, handler] ->
          case Compos.Core.SmtpServer.start(s(name), plist_to_map(spec), handler) do
            {:ok, detail} -> smtp_server_detail(detail)
            {:error, msg} -> raise_scheme("smtp-server-start!: #{msg}")
          end
        end,
      {"smtp-server-stop!", "(smtp-server-stop! NAME) — stop the named SMTP server."} =>
        fn [name] ->
          Compos.Core.SmtpServer.stop(s(name))
          :void
        end,
      {"smtp-send-raw!",
       "(smtp-send-raw! SPEC FROM TO RAW) — send one RFC 5322 message via SMTP; returns (ok RECEIPT) or (error REASON)."} =>
        fn [spec, from, to, raw] ->
          recipients =
            case to do
              list when is_list(list) -> Enum.map(list, &s/1)
              one -> s(one)
            end

          case Compos.Core.SmtpServer.send_mail(plist_to_map(spec), s(from), recipients, s(raw)) do
            {:ok, receipt} -> [{:sym, "ok"}, receipt]
            {:error, reason} -> [{:sym, "error"}, reason]
          end
        end
    }
  end

  defp smtp_server_detail(detail) do
    [
      {:sym, "name"},
      detail.name,
      {:sym, "host"},
      detail.host,
      {:sym, "port"},
      detail.port,
      {:sym, "domain"},
      detail.domain,
      {:sym, "max-body"},
      detail.max_body
    ]
  end
end
