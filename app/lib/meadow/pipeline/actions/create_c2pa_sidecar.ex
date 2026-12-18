defmodule Meadow.Pipeline.Actions.CreateC2paSidecar do
  @moduledoc """
  Action to sign a FileSet's preservation file, storing its content
  credentials beside it as a C2PA sidecar manifest (`<location>.c2pa`), with
  a description of the sidecar in JSON beside that (`<location>.c2pa.json`).

  The manifest's history comes from the provenance file named on the ingest
  sheet (see `Meadow.Ingest.Provenance`), followed by what Meadow did with the
  file. A FileSet with no provenance file gets no sidecar.

  Content credentials are an addition to the file, not a condition of
  ingesting it, so nothing that goes wrong here fails the FileSet: the reason
  is logged and recorded in the action's notes, the FileSet keeps its
  reference to the provenance file, and the pipeline moves on.

  Subscribes to:
  *

  """
  alias Meadow.AWS.S3
  alias Meadow.Config
  alias Meadow.Data.{ActionStates, FileSets}
  alias Meadow.Ingest.Provenance
  alias Meadow.Pipeline.Actions.{CopyFileToPreservation, GenerateFileSetDigests}
  alias Meadow.Utils.Lambda
  use Meadow.Pipeline.Actions.Common

  @timeout 240_000

  @provenance_file "provenance_file"
  @sidecar "c2pa_sidecar"
  @sidecar_json "c2pa_json"

  @event_types "http://id.loc.gov/vocabulary/preservation/eventType/"

  def actiondoc, do: "Create C2PA sidecar manifest"

  def already_complete?(file_set, _) do
    file_set
    |> FileSets.derivative(@provenance_file)
    |> is_nil()
  end

  # A replacement file isn't the file the provenance file describes, and the
  # sidecar of the file it replaces doesn't match its bytes.
  def process(file_set, %{context: "Version"}) do
    ActionStates.set_state!(file_set, __MODULE__, "started")
    discard_content_credentials(file_set)
    ActionStates.set_state!(file_set, __MODULE__, "ok")
    :ok
  end

  def process(file_set, _attributes) do
    ActionStates.set_state!(file_set, __MODULE__, "started")

    case FileSets.derivative(file_set, @provenance_file) do
      nil ->
        ActionStates.set_state!(file_set, __MODULE__, "ok")
        :ok

      provenance_file ->
        file_set
        |> create_sidecar(provenance_file)
        |> handle_result(file_set)
    end
  end

  defp handle_result({:ok, %{"location" => location} = result}, file_set) do
    derivatives =
      file_set
      |> FileSets.derivatives_map()
      |> Map.drop([@provenance_file, @sidecar_json])
      |> Map.put(@sidecar, location)
      |> put_sidecar_json(result)

    FileSets.update_file_set(file_set, %{derivatives: derivatives})

    case result do
      %{"json" => json} when is_binary(json) ->
        ActionStates.set_state!(file_set, __MODULE__, "ok")

      _ ->
        reason = Map.get(result, "jsonError", "Unknown error")
        Logger.error("Content credentials of file set #{file_set.id} not described: #{reason}")

        ActionStates.set_state!(
          file_set,
          __MODULE__,
          "ok",
          "Content credentials created, but not described in JSON: #{reason}"
        )
    end

    :ok
  end

  defp handle_result({:ok, %{"skipped" => reason}}, file_set), do: skip(file_set, reason)

  defp handle_result({:error, {:http_error, status, message}}, _file_set) do
    Logger.warning("HTTP error #{status}: #{inspect(message)}. Retrying.")
    :retry
  end

  defp handle_result({:error, reason}, file_set) when is_binary(reason),
    do: skip(file_set, reason)

  defp handle_result({:error, reason}, file_set), do: skip(file_set, inspect(reason))
  defp handle_result(other, file_set), do: skip(file_set, "Unexpected result: #{inspect(other)}")

  defp put_sidecar_json(derivatives, %{"json" => json}) when is_binary(json),
    do: Map.put(derivatives, @sidecar_json, json)

  defp put_sidecar_json(derivatives, _), do: derivatives

  defp skip(file_set, reason) do
    Logger.error("No content credentials created for file set #{file_set.id}: #{reason}")

    ActionStates.set_state!(
      file_set,
      __MODULE__,
      "ok",
      "Content credentials not created: #{reason}"
    )

    :ok
  end

  defp create_sidecar(file_set, provenance_file) do
    with :ok <- check_file(file_set),
         {:ok, provenance} <- fetch_provenance(provenance_file),
         {:ok, manifest} <- manifest(provenance, file_set) do
      Lambda.invoke(
        Config.lambda_config(:c2pa_sidecar),
        %{
          source: file_set.core_metadata.location,
          target: FileSets.c2pa_sidecar_location(file_set),
          mimeType: file_set.core_metadata.mime_type,
          title: file_set.core_metadata.label || file_set.core_metadata.original_filename,
          digitalSourceType: manifest.digital_source_type,
          actions: manifest.actions
        },
        timeout: @timeout
      )
    end
  end

  # The signer holds the whole file in memory and makes a thumbnail of it, so
  # only images are signed. The file also has to be where its sidecar goes.
  defp check_file(%{core_metadata: %{mime_type: "image/" <> _, location: location}} = file_set) do
    if location == FileSets.preservation_location(file_set),
      do: :ok,
      else: {:error, "#{location} is not in preservation"}
  end

  defp check_file(%{core_metadata: %{mime_type: mime_type}}),
    do: {:error, "#{mime_type || "Unknown"} files are not supported"}

  defp fetch_provenance(location) do
    with %URI{host: bucket, path: "/" <> key} <- URI.parse(location),
         {:ok, content} <- S3.get_object(bucket, key),
         {:ok, provenance} <- Provenance.parse(content) do
      {:ok, provenance}
    else
      {:error, :not_found} -> {:error, "Provenance file #{location} not found"}
      {:error, reason} when is_binary(reason) -> {:error, "Provenance file #{location} #{reason}"}
      {:error, other} -> {:error, "Could not read #{location}: #{inspect(other)}"}
      _ -> {:error, "Invalid provenance file location: #{location}"}
    end
  end

  defp manifest(provenance, file_set) do
    case Provenance.manifest(provenance, file_set.accession_number,
           events: repository_events(file_set)
         ) do
      {:ok, manifest} ->
        {:ok, manifest}

      {:error, :not_found} ->
        {:error, "Provenance file does not describe file #{file_set.accession_number}"}
    end
  end

  # What Meadow did with the file: the end of the history the manifest records.
  defp repository_events(file_set) do
    [
      %{
        type: "ingestion",
        uri: @event_types <> "ing",
        when: DateTime.to_iso8601(file_set.inserted_at),
        detail: "Ingested into the digital repository",
        outcome: "success",
        agents: [meadow()],
        extra: %{
          "fileSet" =>
            %{
              "id" => file_set.id,
              "accessionNumber" => file_set.accession_number,
              "workId" => file_set.work_id
            }
            |> Map.reject(fn {_key, value} -> is_nil(value) end)
        }
      },
      digest_event(file_set),
      %{
        type: "replication",
        uri: @event_types <> "rep",
        when: completed_at(file_set, CopyFileToPreservation),
        detail: "Copied to preservation storage",
        outcome: "success",
        agents: [meadow()]
      }
    ]
    |> Enum.reject(&is_nil/1)
  end

  # The strongest digest on record: which ones there are depends on what the
  # fixity check was asked to compute when the file arrived.
  defp digest_event(file_set) do
    case recorded_digest(file_set.core_metadata) do
      nil ->
        nil

      {algorithm, digest} ->
        %{
          type: "message digest calculation",
          uri: @event_types <> "mes",
          when: completed_at(file_set, GenerateFileSetDigests),
          outcome: "success",
          agents: [meadow()],
          extra: %{
            "fixity" => %{"messageDigestAlgorithm" => algorithm, "messageDigest" => digest}
          }
        }
    end
  end

  defp recorded_digest(core_metadata) do
    [{"SHA-256", :digest_sha256}, {"SHA-1", :digest_sha1}, {"MD5", :digest_md5}]
    |> Enum.find_value(fn {algorithm, field} ->
      case Map.get(core_metadata, field) do
        digest when is_binary(digest) and digest != "" -> {algorithm, digest}
        _ -> nil
      end
    end)
  end

  defp meadow do
    %{
      "name" => "Meadow",
      "type" => "software",
      "role" => "executing program",
      "version" => Config.meadow_version()
    }
  end

  defp completed_at(file_set, action) do
    case ActionStates.get_latest_state(file_set.id, action) do
      %{outcome: "ok", updated_at: %DateTime{} = updated_at} -> DateTime.to_iso8601(updated_at)
      _ -> nil
    end
  end

  defp discard_content_credentials(file_set) do
    derivatives = FileSets.derivatives_map(file_set)

    if Map.has_key?(derivatives, @sidecar),
      do: Logger.warning("Removing the sidecar of the file replaced in file set #{file_set.id}")

    Enum.each([@sidecar, @sidecar_json], fn derivative ->
      with "s3://" <> _ = location <- Map.get(derivatives, derivative),
           %URI{host: bucket, path: "/" <> key} <- URI.parse(location) do
        S3.delete_object(bucket, key)
      end
    end)

    case Map.drop(derivatives, [@provenance_file, @sidecar, @sidecar_json]) do
      ^derivatives -> :ok
      remaining -> FileSets.update_file_set(file_set, %{derivatives: remaining})
    end
  end
end
