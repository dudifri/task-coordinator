FROM mcr.microsoft.com/dotnet/sdk:10.0 AS build
WORKDIR /src
COPY src/TaskCoordinator.Api/TaskCoordinator.Api.csproj src/TaskCoordinator.Api/
RUN dotnet restore src/TaskCoordinator.Api
COPY src/TaskCoordinator.Api/ src/TaskCoordinator.Api/
RUN dotnet publish src/TaskCoordinator.Api -c Release -o /app --no-restore

FROM mcr.microsoft.com/dotnet/aspnet:10.0
WORKDIR /app
COPY --from=build /app .
USER $APP_UID
ENTRYPOINT ["dotnet", "TaskCoordinator.Api.dll"]
