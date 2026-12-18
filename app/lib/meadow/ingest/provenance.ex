defmodule Meadow.Ingest.Provenance do
  @moduledoc """
  The provenance file that can accompany a work on an ingest sheet (the
  optional `provenance` column), and its projection into C2PA.

  The file is a JSON document written by the digitization workflow before
  ingest. It describes one work: its files, and the PREMIS events and agents
  of their capture and processing. Meadow doesn't keep it. At ingest, each
  file's share of it becomes the actions of a C2PA manifest for that file,
  which is signed and stored beside the preservation file as a sidecar (see
  `Meadow.Pipeline.Actions.CreateC2paSidecar`).

  The manifest is public, and the file was written for internal use, so only
  part of it is carried over:

    * Events are a file's own history: those that produced it or acted on it,
      not those that used it as the source of another file.
    * People are never named. Agents are limited to software, hardware and
      organizations, and reduced to name, type, role and version, which leaves
      out serial numbers and notes.
    * Embedded metadata (`exif`, `mediainfo`) and the work's description are
      left out.

  The file's free text (`eventDetail`, `outcomeDetail`) is carried over as
  written.
  """

  # Entity-specific namespace for custom actions and parameters (C2PA 6.2.1),
  # shared with Meadow.AI.Provenance.Export.C2PA.
  @namespace "edu.northwestern.library"

  @premis_parameter @namespace <> ".premis"
  @rights_parameter @namespace <> ".rights"
  @image_quality_parameter @namespace <> ".imageQuality"

  # Used when the file doesn't name one. Everything that reaches Meadow with a
  # provenance file is a digitization of a physical item.
  @default_digital_source_type "http://cv.iptc.org/newscodes/digitalsourcetype/digitalCapture"

  # PREMIS event types with a C2PA action of the same meaning. The rest don't
  # change the asset and are recorded as entity-specific actions.
  @standard_actions %{
    "metadata modification" => "c2pa.edited.metadata",
    "modification" => "c2pa.edited"
  }

  @public_agent_types ~w(software hardware organization)
  @rights_fields ~w(copyrightNotice creditLine statementUri statementLabel usageTerms)
  @image_quality_fields ~w(overallRating scope targetType dateAnalyzed)

  @typedoc """
  An event Meadow adds to a file's history, in the shape this module reduces
  the file's own events to. `extra` is merged into the action's PREMIS
  parameter.
  """
  @type event :: %{
          required(:type) => String.t(),
          optional(:uri) => String.t() | nil,
          optional(:when) => String.t() | nil,
          optional(:detail) => String.t() | nil,
          optional(:outcome) => String.t() | nil,
          optional(:outcome_detail) => String.t() | nil,
          optional(:agents) => [map()],
          optional(:extra) => map()
        }

  @doc """
  Decode a provenance file. An error is a phrase that completes "<file> ...".
  """
  @spec parse(binary()) :: {:ok, map()} | {:error, String.t()}
  def parse(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"files" => [_ | _]} = doc} -> {:ok, doc}
      {:ok, _} -> {:error, "does not describe any files"}
      {:error, _} -> {:error, "is not valid JSON"}
    end
  end

  @doc """
  The accession numbers of the files a provenance file describes.
  """
  @spec accession_numbers(map()) :: MapSet.t(String.t())
  def accession_numbers(doc) do
    doc
    |> files()
    |> Enum.flat_map(&file_ids/1)
    |> MapSet.new()
  end

  @doc """
  What a C2PA manifest for one of the work's files is built from: the digital
  source type of the file and its actions, ready to pass to the signer.

  The first action is the file's `c2pa.created`; the rest follow in date
  order. `events` are added after the file's own.
  """
  @spec manifest(map(), String.t(), events: [event()]) ::
          {:ok, %{digital_source_type: String.t(), actions: [map()]}} | {:error, :not_found}
  def manifest(doc, accession_number, opts \\ []) do
    case file(doc, accession_number) do
      nil ->
        {:error, :not_found}

      file ->
        digital_source_type = digital_source_type(doc)
        {created, history} = doc |> file_events(file) |> split_created()

        history =
          (with_image_quality(history, image_quality_runs(doc, file)) ++
             Keyword.get(opts, :events, []))
          |> sort_events()
          |> Enum.map(&action(&1, action_name(&1)))

        {:ok,
         %{
           digital_source_type: digital_source_type,
           actions: [created_action(created, digital_source_type, doc) | history]
         }}
    end
  end

  defp file(doc, accession_number) do
    files = files(doc)

    Enum.find(files, &(&1["accessionNumber"] == accession_number)) ||
      Enum.find(files, &(&1["id"] == accession_number))
  end

  defp files(doc), do: doc |> Map.get("files") |> list() |> Enum.filter(&is_map/1)

  defp file_ids(file),
    do: [file["accessionNumber"], file["id"]] |> Enum.filter(&present?/1) |> Enum.uniq()

  defp digital_source_type(doc) do
    case doc do
      %{"c2pa" => %{"digitalSourceType" => uri}} when is_binary(uri) and uri != "" -> uri
      _ -> @default_digital_source_type
    end
  end

  # The file's events, reduced to what the manifest will say about them.
  defp file_events(doc, file) do
    ids = file_ids(file)

    agents =
      doc |> Map.get("agents") |> list() |> Enum.filter(&is_map/1) |> Map.new(&{&1["id"], &1})

    doc
    |> Map.get("events")
    |> list()
    |> Enum.filter(&is_map/1)
    |> Enum.flat_map(fn event ->
      case role(event, ids) do
        nil -> []
        role -> [event(event, role, agents)]
      end
    end)
  end

  # How an event relates to the file: `:outcome` if the event produced it,
  # `:subject` if the event acted on it, nil if the file was only its source.
  defp role(event, ids) do
    roles =
      event
      |> Map.get("linkingObjects")
      |> list()
      |> Enum.filter(&(is_map(&1) and &1["objectId"] in ids))
      |> Enum.map(& &1["role"])

    cond do
      "outcome" in roles -> :outcome
      Enum.any?(roles, &(&1 != "source")) -> :subject
      true -> nil
    end
  end

  defp event(event, role, agents) do
    type = if is_map(event["eventType"]), do: event["eventType"], else: %{}

    %{
      role: role,
      type: string(type["label"]),
      uri: string(type["uri"]),
      when: timestamp(event["eventDateTime"]),
      detail: string(event["eventDetail"]),
      outcome: string(event["outcome"]),
      outcome_detail: string(event["outcomeDetail"]),
      agents: linked_agents(event, agents)
    }
  end

  defp linked_agents(event, agents) do
    event
    |> Map.get("linkingAgents")
    |> list()
    |> Enum.filter(&is_map/1)
    |> Enum.flat_map(fn link ->
      case Map.get(agents, link["agentId"]) do
        %{"agentType" => type} = agent when type in @public_agent_types ->
          [
            prune(%{
              "name" => string(agent["name"]),
              "type" => type,
              "role" => string(link["role"]),
              "version" => version(agent["version"])
            })
          ]

        _ ->
          []
      end
    end)
    |> Enum.filter(&Map.has_key?(&1, "name"))
  end

  # A manifest opens with exactly one c2pa.created action (C2PA 18.15.2): the
  # earliest event that produced the file.
  defp split_created(events) do
    case events |> Enum.filter(&(&1.role == :outcome)) |> sort_events() do
      [created | _] -> {created, List.delete(events, created)}
      [] -> {nil, events}
    end
  end

  defp created_action(event, digital_source_type, doc) do
    (event || %{})
    |> action("c2pa.created")
    |> Map.put("digitalSourceType", digital_source_type)
    |> put_parameter(@rights_parameter, rights(doc))
  end

  defp rights(doc) do
    case doc do
      %{"work" => %{"rights" => %{} = rights}} ->
        rights |> Map.take(@rights_fields) |> Map.new(fn {k, v} -> {k, string(v)} end) |> prune()

      _ ->
        %{}
    end
  end

  # A result of the image quality software for one of the file's capture
  # sessions. A validation event that ran the same software carries the result;
  # a result with no such event is reported as a validation of its own.
  defp with_image_quality(history, runs) do
    {matched, unmatched} =
      Enum.split_with(runs, fn run -> Enum.any?(history, &image_quality_event?(&1, run)) end)

    history =
      Enum.map(history, fn event ->
        case Enum.filter(matched, &image_quality_event?(event, &1)) do
          [] -> event
          runs -> Map.put(event, :image_quality, Enum.map(runs, &image_quality/1))
        end
      end)

    history ++ Enum.map(unmatched, &image_quality_event/1)
  end

  defp image_quality_event(run) do
    %{
      type: "validation",
      uri: "http://id.loc.gov/vocabulary/preservation/eventType/val",
      when: timestamp(run["dateAnalyzed"]),
      outcome: string(run["overallRating"]),
      agents:
        run
        |> software()
        |> List.wrap()
        |> Enum.map(&Map.merge(&1, %{"type" => "software", "role" => "executing program"})),
      image_quality: [image_quality(run)]
    }
  end

  defp image_quality_runs(doc, file) do
    ids = file |> Map.get("imageQualityRunIds") |> list()

    doc
    |> Map.get("imageQuality")
    |> list()
    |> Enum.filter(&(is_map(&1) and &1["id"] in ids))
  end

  defp image_quality_event?(%{type: type, agents: agents}, run) when is_binary(type) do
    with "validation" <- String.downcase(type),
         %{"name" => name} <- software(run) do
      Enum.any?(agents, &(&1["type"] == "software" and &1["name"] == name))
    else
      _ -> false
    end
  end

  defp image_quality_event?(_event, _run), do: false

  defp software(%{"software" => %{} = software}) do
    case prune(%{"name" => string(software["name"]), "version" => version(software["version"])}) do
      %{"name" => _} = software -> software
      _ -> nil
    end
  end

  defp software(_run), do: nil

  defp image_quality(run) do
    standard = if is_map(run["standard"]), do: run["standard"], else: %{}

    run
    |> Map.take(@image_quality_fields)
    |> Map.new(fn {k, v} -> {k, string(v)} end)
    |> Map.merge(%{
      "software" => software(run),
      "standard" =>
        prune(%{
          "name" => string(standard["name"]),
          "profileName" => string(standard["profileName"]),
          "levelRequested" => string(standard["levelRequested"])
        })
    })
    |> prune()
  end

  # Dated events in date order, then undated ones as they were given.
  defp sort_events(events) do
    events
    |> Enum.with_index()
    |> Enum.sort_by(fn {event, index} ->
      case unix(event[:when]) do
        nil -> {1, index}
        unix -> {0, unix}
      end
    end)
    |> Enum.map(&elem(&1, 0))
  end

  defp action_name(%{type: type}) when is_binary(type) do
    key = String.downcase(type)
    Map.get(@standard_actions, key) || "#{@premis_parameter}.#{camelize(key)}"
  end

  defp action_name(_event), do: "#{@premis_parameter}.event"

  defp action(event, name) do
    prune(%{
      "action" => name,
      "when" => event[:when],
      "softwareAgent" => software_agent(event[:agents] || []),
      "description" => event[:detail],
      "parameters" =>
        prune(%{
          @premis_parameter =>
            %{
              "eventType" => event[:type],
              "eventTypeUri" => event[:uri],
              "outcome" => event[:outcome],
              "outcomeDetail" => event[:outcome_detail],
              "agents" => event[:agents]
            }
            |> Map.merge(event[:extra] || %{})
            |> prune(),
          @image_quality_parameter => event[:image_quality]
        })
    })
  end

  # The program that carried the event out, as a C2PA generator-info map.
  defp software_agent(agents) do
    software = Enum.filter(agents, &(&1["type"] == "software"))

    case Enum.find(software, &(&1["role"] == "executing program")) || List.first(software) do
      nil -> nil
      agent -> Map.take(agent, ["name", "version"])
    end
  end

  defp put_parameter(action, _key, value) when value == %{}, do: action

  defp put_parameter(action, key, value),
    do: Map.update(action, "parameters", %{key => value}, &Map.put(&1, key, value))

  # "message digest calculation" -> "messageDigestCalculation"
  defp camelize(label) do
    case String.split(label, ~r/[^a-z0-9]+/, trim: true) do
      [] -> "event"
      [first | rest] -> Enum.join([first | Enum.map(rest, &String.capitalize/1)])
    end
  end

  # A C2PA `when` is an RFC 3339 date-time; anything else is left out.
  defp timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, _datetime, _offset} -> value
      _ -> nil
    end
  end

  defp timestamp(_value), do: nil

  defp unix(nil), do: nil

  defp unix(value) do
    {:ok, datetime, _offset} = DateTime.from_iso8601(value)
    DateTime.to_unix(datetime, :microsecond)
  end

  defp version(value) when is_number(value), do: to_string(value)
  defp version(value), do: string(value)

  defp string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp string(_value), do: nil

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp list(value) when is_list(value), do: value
  defp list(_value), do: []

  # Absent values are dropped rather than serialized as nulls into what will
  # become CBOR with typed, optional fields.
  defp prune(map) when is_map(map) do
    map
    |> Enum.reject(fn {_key, value} -> value in [nil, [], %{}] end)
    |> Map.new()
  end
end
