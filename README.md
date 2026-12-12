# Import UEM Sensors on macOS

This script can be run on macOS to import sensors into Workspace ONE UEM using oAUTH

Save the script file locally. Nothing to edit in the script directly.

Copy all of your UEM sensors into a directory.

In the UEM Console Configurations page open oAuth and generate a new oAuth Token and Secret. Copy it to your scratch pad. The oAuth token will be used in the command line for "--client-id"

On macOS in Terminal replace 1234 below with the Client Secret and run:

export WS1_CLIENT_SECRET=1234 

This ensures the oAuth Client Secret never leaves your device.

now run the import after updating the attributes in the sample below:

zsh tools/import_sensor_samples.zsh --server https://as1234.awmdm.com --client-id 1234 --region na --org-name "Friendly UEM OG Name" --dir /Users/bgarmon/Downloads/whereIputmysensors/ --sg-name "Name of SmartGroup to Assign Sensors To" --trigger-type SCHEDULEANDEVENT --startup --login --dry-run

After adding a sensor to the UEM console, to make changes, add "--update" to modify existing sensors.

